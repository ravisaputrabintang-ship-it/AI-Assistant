import AppKit
import Foundation
import PipCore
import PipServices

/// Result of directly injecting text into the active window.
public enum TextInjectionResult: Equatable, Sendable {
    case insertedViaAX
    case insertedViaClipboardPaste
    case insertedViaTyping
    case copiedToClipboardFallback(reason: String)
    case blocked(reason: String)
    case failed(reason: String)

    public var succeeded: Bool {
        switch self {
        case .insertedViaAX, .insertedViaClipboardPaste, .insertedViaTyping, .copiedToClipboardFallback: true
        case .blocked, .failed: false
        }
    }

    public var usedFallback: Bool {
        if case .copiedToClipboardFallback = self { return true }
        return false
    }
}

/// Fast, reliable direct text injector into the currently focused desktop window across ALL macOS apps:
/// - Hard-blocks confirmed password fields (`AXSecureTextField` / active secure event input).
/// - Gracefully falls back to copying text to the clipboard if Accessibility permission is missing.
/// - Strategy A: Native AX direct insertion (`kAXSelectedTextAttribute`) for zero-clipboard native apps.
/// - Strategy B: `changeCount`-safe atomic clipboard paste (`⌘V`), ideal for tables (`\t`/`\n`), docs, Electron & browsers.
@MainActor
public final class TextInjector {
    private let controller: MacController
    private let permissions: any PermissionChecking
    private let workspace: any WorkspaceProviding
    private let pasteboard: NSPasteboard

    public init(controller: MacController,
                permissions: any PermissionChecking = MacPermissionChecker(),
                workspace: (any WorkspaceProviding)? = nil,
                pasteboard: NSPasteboard = .general) {
        self.controller = controller
        self.permissions = permissions
        self.workspace = workspace ?? MacWorkspaceProvider(accessibility: controller.accessibility)
        self.pasteboard = pasteboard
    }

    public func inject(_ text: String,
                       into targetApp: NSRunningApplication? = nil,
                       preferTabularPaste: Bool = false,
                       preferKeystrokes: Bool = false) async -> TextInjectionResult {
        guard !text.isEmpty else { return .failed(reason: "Nothing to insert.") }
        guard permissions.accessibilityGranted() else {
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
            PipLog.info("text inject fallback=clipboard len=\(text.count) reason=missing-accessibility")
            return .copiedToClipboardFallback(
                reason: "Accessibility is off — copied text to your clipboard so you can press ⌘V. Enable Accessibility in Control Center → Permissions for automatic typing."
            )
        }

        if let targetApp, !targetApp.isTerminated,
           NSWorkspace.shared.frontmostApplication?.processIdentifier != targetApp.processIdentifier {
            targetApp.activate()
            try? await Task.sleep(for: .milliseconds(180))
        }

        // Check focus security off-main-thread. Hard-block confirmed password fields & active secure input.
        // Note: `.unknown` (unexposed canvas/Electron AX tree while `IsSecureEventInputEnabled() == false`)
        // is allowed through so universal apps (Canva, CapCut, Google Sheets, Figma, VS Code, Notion) work reliably.
        let focus = await workspace.focusSecurity()
        switch focus {
        case .passwordField, .secureInputOn:
            return .blocked(reason: ControlRules.secureMessage(focus) ?? "Cannot insert into a password field.")
        case .notSecure, .unknown:
            break
        }

        // Strategy A: Native AX direct insertion (skip for multi-cell tabular text or explicit keystroke mode)
        let isTabular = preferTabularPaste || text.contains("\t")
        if !isTabular, !preferKeystrokes, focus == .notSecure {
            if await workspace.insertTextDirectly(text) {
                PipLog.info("text injected via AX len=\(text.count)")
                return .insertedViaAX
            }
        }

        // Strategy B: OS keystroke injection when requested (never mutates clipboard)
        if preferKeystrokes {
            await controller.type(text)
            PipLog.info("text injected via keystrokes len=\(text.count)")
            return .insertedViaTyping
        }

        // Strategy C: Atomic clipboard-preserving ⌘V paste
        await controller.paste(text, pasteboard: pasteboard, settleMs: 260)
        PipLog.info("text injected via clipboard paste len=\(text.count) tabular=\(isTabular)")
        return .insertedViaClipboardPaste
    }
}
