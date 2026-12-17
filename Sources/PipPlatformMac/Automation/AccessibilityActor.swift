import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation
import PipCore
import PipServices

/// Dedicated off-main-thread actor executing ALL synchronous macOS Accessibility (`AXUIElement`) and
/// `CGWindowListCopyWindowInfo` Mach IPC calls with a bounded 400 ms messaging timeout.
/// Prevents slow Chromium/Electron/creative apps from ever freezing Pip's UI or stop-key handling.
public actor AccessibilityActor {
    public static let messagingTimeout: Float = 0.4

    private static let interactiveRoles: Set<String> = [
        "AXButton", "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox",
        "AXPopUpButton", "AXMenuButton", "AXCheckBox", "AXRadioButton",
        "AXTab", "AXTabGroup", "AXLink", "AXMenuItem", "AXSlider", "AXSwitch",
        "AXIncrementor", "AXSegmentedControl", "AXDisclosureTriangle",
    ]

    public init() {}

    // MARK: Focus & Security

    public func focusSecurity() -> FocusSecurity {
        let secureInput = IsSecureEventInputEnabled()
        var v: CFTypeRef?
        var focusErr = AXUIElementCopyAttributeValue(Self.systemWide(), kAXFocusedUIElementAttribute as CFString, &v)
        if focusErr == .success, v == nil || CFGetTypeID(v!) != AXUIElementGetTypeID() { focusErr = .failure }
        var role: CFTypeRef?, sub: CFTypeRef?
        var roleErr = AXError.success, subErr = AXError.success
        if focusErr == .success, let v {
            let el = v as! AXUIElement
            AXUIElementSetMessagingTimeout(el, Self.messagingTimeout)
            roleErr = AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &role)
            subErr = AXUIElementCopyAttributeValue(el, kAXSubroleAttribute as CFString, &sub)
        }
        return Self.secureDecision(secureInputOn: secureInput, focusError: focusErr,
                                   roleError: roleErr, role: role as? String,
                                   subroleError: subErr, subrole: sub as? String)
    }

    /// Pure security decision function (shared with `MacController.secureDecision`).
    public nonisolated static func secureDecision(secureInputOn: Bool, focusError: AXError,
                                                  roleError: AXError, role: String?,
                                                  subroleError: AXError, subrole: String?) -> FocusSecurity {
        let secureRole = "AXSecureTextField"
        if focusError == .success {
            if roleError == .success, role == secureRole { return .passwordField }
            if subroleError == .success, subrole == secureRole { return .passwordField }
        }
        if secureInputOn { return .secureInputOn }
        if focusError == .noValue { return .notSecure }
        guard focusError == .success else { return .unknown }
        guard roleError == .success else { return .unknown }
        if subroleError == .noValue || subroleError == .attributeUnsupported { return .notSecure }
        guard subroleError == .success else { return .unknown }
        return .notSecure
    }

    /// Asks Chromium/Electron apps to expose their full Accessibility tree (`AXManualAccessibility`).
    @discardableResult
    public func enableAccessibility(pid: pid_t) -> AXError {
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, Self.messagingTimeout)
        return AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    }

    // MARK: Element Inspection & Semantic Tree

    public func label(at p: CGPoint) -> String? {
        var found: AXUIElement?
        guard AXUIElementCopyElementAtPosition(Self.systemWide(), Float(p.x), Float(p.y), &found) == .success,
              var el = found else { return nil }
        for level in 0...2 {
            AXUIElementSetMessagingTimeout(el, Self.messagingTimeout)
            var parts: [String] = []
            for attr in [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute] {
                if let s = Self.string(el, attr as String), !s.isEmpty { parts.append(s) }
            }
            if !Self.isSecure(el), let s = Self.string(el, kAXValueAttribute as String), !s.isEmpty {
                parts.append(String(s.prefix(100)))
            }
            if !parts.isEmpty { return parts.joined(separator: " | ") }
            guard level < 2 else { break }
            var parent: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, kAXParentAttribute as CFString, &parent) == .success,
                  let parent, CFGetTypeID(parent) == AXUIElementGetTypeID() else { break }
            el = parent as! AXUIElement
        }
        return nil
    }

    /// Walks the frontmost application's visible Accessibility tree and extracts up to `maxElements`
    /// interactive UI controls with exact screen frames for universal semantic automation.
    public func inspectApp(pid: pid_t, appName: String, bundleID: String, maxElements: Int = 60) -> UISnapshot {
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, Self.messagingTimeout)
        // Enable Chromium/Electron accessibility tree automatically across browsers, creative & chat apps
        let lower = bundleID.lowercased()
        let manualAXNeedles = [
            "chrome", "chromium", "electron", "brave", "edgemac", "thebrowser", "opera", "vivaldi",
            "vscode", "slack", "discord", "notion", "figma", "canva", "lvoverseas", "whatsapp", "jp.naver.line",
        ]
        if manualAXNeedles.contains(where: { lower.contains($0) }) {
            _ = AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        }

        var focusedRef: CFTypeRef?
        let hasFocused = AXUIElementCopyAttributeValue(appEl, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success
        let focusedEl: AXUIElement? = (hasFocused && focusedRef != nil && CFGetTypeID(focusedRef!) == AXUIElementGetTypeID())
            ? (focusedRef as! AXUIElement) : nil

        var winRef: CFTypeRef?
        let rootEl: AXUIElement
        var winTitle: String?
        if AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &winRef) == .success,
           let w = winRef, CFGetTypeID(w) == AXUIElementGetTypeID() {
            rootEl = (w as! AXUIElement)
            AXUIElementSetMessagingTimeout(rootEl, Self.messagingTimeout)
            winTitle = Self.string(rootEl, kAXTitleAttribute as String)
        } else {
            rootEl = appEl
        }

        var collected: [UIElementNode] = []
        var visited = 0
        let maxVisits = 600
        var queue: [(AXUIElement, Int)] = [(rootEl, 0)]

        while !queue.isEmpty && collected.count < maxElements && visited < maxVisits {
            let (el, depth) = queue.removeFirst()
            visited += 1
            AXUIElementSetMessagingTimeout(el, Self.messagingTimeout)

            let role = Self.string(el, kAXRoleAttribute as String) ?? ""
            if Self.interactiveRoles.contains(role), !Self.isSecure(el), let rect = Self.frame(of: el),
               rect.width >= 4, rect.height >= 4 {
                let title = Self.bestTitle(of: el)
                let val = Self.string(el, kAXValueAttribute as String).map { String($0.prefix(40)) }
                let isFocused = focusedEl.map { CFEqual($0, el) } ?? false
                if !title.isEmpty || (val?.isEmpty == false) || role.contains("Text") || isFocused {
                    collected.append(UIElementNode(
                        id: collected.count + 1,
                        role: role.replacingOccurrences(of: "AX", with: ""),
                        title: title.isEmpty ? role.replacingOccurrences(of: "AX", with: "") : title,
                        valuePreview: val,
                        frame: rect,
                        isEnabled: Self.bool(el, kAXEnabledAttribute as String) ?? true,
                        isFocused: isFocused
                    ))
                }
            }

            if depth < 8 {
                var childrenRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &childrenRef) == .success,
                   let children = childrenRef as? [AXUIElement] {
                    for child in children.prefix(80) {
                        queue.append((child, depth + 1))
                    }
                }
            }
        }

        return UISnapshot(appName: appName, bundleID: bundleID, windowTitle: winTitle, elements: collected)
    }

    // MARK: Direct Text Read & AX Injection

    /// Reads the currently selected text from the focused UI element (returns nil if unavailable or secure).
    public func readSelectedText() -> String? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(Self.systemWide(), kAXFocusedUIElementAttribute as CFString, &v) == .success,
              let v, CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        let el = v as! AXUIElement
        AXUIElementSetMessagingTimeout(el, Self.messagingTimeout)
        guard !Self.isSecure(el) else { return nil }
        if let selected = Self.string(el, kAXSelectedTextAttribute as String), !selected.isEmpty {
            return selected
        }
        return nil
    }

    /// Strategy A direct text injection: writes directly into the focused element's `kAXSelectedTextAttribute`
    /// without touching the clipboard. Returns true if the target app accepted the AX mutation.
    public func insertTextDirectly(_ text: String) -> Bool {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(Self.systemWide(), kAXFocusedUIElementAttribute as CFString, &v) == .success,
              let v, CFGetTypeID(v) == AXUIElementGetTypeID() else { return false }
        let el = v as! AXUIElement
        AXUIElementSetMessagingTimeout(el, Self.messagingTimeout)
        guard !Self.isSecure(el), !IsSecureEventInputEnabled() else { return false }
        // Verify the attribute is actually settable before attempting write
        var settable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(el, kAXSelectedTextAttribute as CFString, &settable) == .success,
              settable.boolValue else { return false }
        return AXUIElementSetAttributeValue(el, kAXSelectedTextAttribute as CFString, text as CFString) == .success
    }

    // MARK: Window Metadata & Raising

    /// Captures a rich `ActiveWindowContext` (window title, frame, app/web-app category, focused control, selection)
    /// off `@MainActor` within the 400 ms AX timeout.
    public func activeWindowContext(pid: pid_t, appName: String, bundleID: String) -> ActiveWindowContext {
        let info = frontWindowInfo(pid: pid)
        var title = info.title
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, Self.messagingTimeout)

        // If CGWindowList omitted the window title (common when Screen Recording is off), read AXFocusedWindow title.
        if title == nil || title?.isEmpty == true {
            var winRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &winRef) == .success,
               let w = winRef, CFGetTypeID(w) == AXUIElementGetTypeID() {
                let winEl = w as! AXUIElement
                AXUIElementSetMessagingTimeout(winEl, Self.messagingTimeout)
                title = Self.string(winEl, kAXTitleAttribute as String)
            }
        }

        let focused = focusedElementMetadata(pid: pid)
        return ActiveWindowContext(
            appName: appName,
            bundleID: bundleID,
            windowTitle: title,
            focusedElementRole: focused.role,
            focusedElementLabel: focused.label,
            selectedTextPreview: focused.selectedText,
            windowFrame: info.frame
        )
    }

    /// Reads role, label, and non-secure selected text preview of the focused UI element in `pid`.
    public func focusedElementMetadata(pid: pid_t) -> (role: String?, label: String?, selectedText: String?) {
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, Self.messagingTimeout)
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXFocusedUIElementAttribute as CFString, &v) == .success,
              let v, CFGetTypeID(v) == AXUIElementGetTypeID() else {
            return (nil, nil, nil)
        }
        let el = v as! AXUIElement
        AXUIElementSetMessagingTimeout(el, Self.messagingTimeout)
        let role = Self.string(el, kAXRoleAttribute as String)
        if Self.isSecure(el) {
            return (role, "Password", nil)
        }
        let label = Self.bestTitle(of: el)
        let selected = Self.string(el, kAXSelectedTextAttribute as String).flatMap { s -> String? in
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : String(trimmed.prefix(120))
        }
        return (role, label.isEmpty ? nil : label, selected)
    }

    /// Finds an open window in `pid` whose title contains `matchingTitle` (case-insensitive), sets it main, and raises it.
    public func raiseWindow(pid: pid_t, matchingTitle: String) -> Bool {
        let needle = matchingTitle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return true }
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, Self.messagingTimeout)
        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let windows = windowsRef as? [AXUIElement] else {
            return false
        }
        for win in windows {
            AXUIElementSetMessagingTimeout(win, Self.messagingTimeout)
            if let title = Self.string(win, kAXTitleAttribute as String),
               title.lowercased().contains(needle) {
                _ = AXUIElementSetAttributeValue(win, kAXMainAttribute as CFString, kCFBooleanTrue)
                _ = AXUIElementPerformAction(win, kAXRaiseAction as CFString)
                return true
            }
        }
        return false
    }

    public func frontWindowInfo(pid: pid_t) -> (title: String?, center: CGPoint?, frame: CGRect?) {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return (nil, nil, nil)
        }
        for w in list {
            guard (w[kCGWindowOwnerPID as String] as? Int32) == pid,
                  (w[kCGWindowLayer as String] as? Int) == 0,
                  let dict = w[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: dict as CFDictionary) else { continue }
            let title = w[kCGWindowName as String] as? String
            return (title, CGPoint(x: r.midX, y: r.midY), r)
        }
        return (nil, nil, nil)
    }

    // MARK: Private Helpers

    private static func systemWide() -> AXUIElement {
        let el = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(el, Self.messagingTimeout)
        return el
    }

    private static func string(_ el: AXUIElement, _ attr: String) -> String? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success else { return nil }
        return v as? String
    }

    private static func bool(_ el: AXUIElement, _ attr: String) -> Bool? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success else { return nil }
        return v as? Bool
    }

    private static func isSecure(_ el: AXUIElement) -> Bool {
        string(el, kAXRoleAttribute as String) == "AXSecureTextField"
            || string(el, kAXSubroleAttribute as String) == "AXSecureTextField"
    }

    private static func bestTitle(of el: AXUIElement) -> String {
        for attr in [kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute, kAXHelpAttribute] {
            if let s = string(el, attr as String)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                return s
            }
        }
        return ""
    }

    private static func frame(of el: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posRef, let sizeRef,
              CFGetTypeID(posRef) == AXValueGetTypeID(),
              CFGetTypeID(sizeRef) == AXValueGetTypeID() else { return nil }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        guard AXValueGetValue(posRef as! AXValue, .cgPoint, &pt),
              AXValueGetValue(sizeRef as! AXValue, .cgSize, &sz) else { return nil }
        return CGRect(origin: pt, size: sz)
    }
}
