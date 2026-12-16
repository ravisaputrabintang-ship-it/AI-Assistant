import CoreGraphics
import Foundation

/// High-level semantic profile of the user's active desktop window, including web apps running inside browsers.
public enum AppCategory: Equatable, Sendable {
    /// Browser window; `site` names a detected web app (e.g. "Canva", "Figma", "Google Docs", "Google Sheets", "Gmail").
    case browserWebApp(site: String?)
    /// Creative canvas, 3D, or video/audio editing software (CapCut, DaVinci Resolve, Blender, Premiere, Figma, Canva desktop).
    case videoOrCreativeEditor
    /// Messaging, chat, email, or video-call client (WhatsApp, Discord, LINE, Slack, Mail, Messages, Zoom).
    case messagingOrMail
    /// IDE, code editor, or terminal emulator (VS Code, Xcode, Antigravity, Terminal, iTerm2).
    case codeOrTerminal
    /// General productivity, spreadsheet, document, or native OS utility (Finder, Notes, Notion, Excel, Word, Preview).
    case productivityOrNative
    case unknown

    public var label: String {
        switch self {
        case .browserWebApp(let site):
            return site.map { "Browser Web App (\($0))" } ?? "Web Browser"
        case .videoOrCreativeEditor:
            return "Creative / Video Editor"
        case .messagingOrMail:
            return "Messaging / Email"
        case .codeOrTerminal:
            return "Code Editor / Terminal"
        case .productivityOrNative:
            return "Desktop Productivity / OS"
        case .unknown:
            return "Desktop Application"
        }
    }

    /// Guidance tailored to the active app profile so the LLM chooses the most reliable control primitives immediately.
    public var automationHint: String {
        switch self {
        case .browserWebApp(let site):
            if let site, ["Canva", "Figma"].contains(site) {
                return "Canvas web app (\(site)): central design canvas elements may not appear in Accessibility; use inspect_active_ui for sidebars/toolbars, and capture_screen + normalized [y,x] coordinates, ui_move_mouse hover, ui_drag, or modifier clicks (shift+click) for canvas objects."
            }
            if site == "Google Sheets" {
                return "Spreadsheet web app: prefer inject_text with tab-separated columns (\\t) and newline rows (\\n) for multi-cell data, and end single-cell ui_type with \\t or \\n."
            }
            return "Web browser: prefer semantic element_id clicks for page buttons/links, targeted ui_scroll over panes, and cmd+l / cmd+t / cmd+f shortcuts."
        case .videoOrCreativeEditor:
            return "Creative/Video editor: timelines and viewports are custom-rendered canvases; combine standard editor shortcuts (space play/pause, cmd+b split, cmd+z undo), ui_move_mouse to hover/scrub playheads, ui_drag for clips/handles, and [y,x] visual clicks."
        case .messagingOrMail:
            return "Messaging/Email app: insert drafted text directly into the compose box via inject_text; NEVER click Send or press Return/Cmd+Return to transmit an external message unless the user explicitly asked to send it."
        case .codeOrTerminal:
            return "Code editor/Terminal: prefer inject_text for code snippets and keyboard shortcuts for navigation; never execute destructive shell deletions without confirmation."
        case .productivityOrNative, .unknown:
            return "Desktop app: prefer inspect_active_ui element_id clicks, inject_text for text fields, and standard macOS shortcuts."
        }
    }
}

/// Snapshot of the frontmost window and focused control, captured off-main-thread before intent routing.
public struct ActiveWindowContext: Equatable, Sendable {
    public var appName: String
    public var bundleID: String
    public var windowTitle: String?
    public var category: AppCategory
    public var focusedElementRole: String?
    public var focusedElementLabel: String?
    public var selectedTextPreview: String?
    public var windowFrame: CGRect?

    public init(appName: String,
                bundleID: String,
                windowTitle: String? = nil,
                category: AppCategory? = nil,
                focusedElementRole: String? = nil,
                focusedElementLabel: String? = nil,
                selectedTextPreview: String? = nil,
                windowFrame: CGRect? = nil) {
        self.appName = appName
        self.bundleID = bundleID
        self.windowTitle = windowTitle
        self.category = category ?? Self.inferCategory(bundleID: bundleID, appName: appName, windowTitle: windowTitle)
        self.focusedElementRole = focusedElementRole
        self.focusedElementLabel = focusedElementLabel
        self.selectedTextPreview = selectedTextPreview
        self.windowFrame = windowFrame
    }

    /// True when focus currently sits inside an editable text control (where Backspace/Delete edits text rather than trashing files).
    public var isFocusedTextEditable: Bool {
        guard let role = focusedElementRole?.lowercased() else { return false }
        return role.contains("textfield") || role.contains("textarea") || role.contains("searchfield") || role.contains("combobox")
    }

    public func promptSummary() -> String {
        var parts = ["Active App: \(appName) [\(category.label)]"]
        if let title = windowTitle, !title.isEmpty {
            parts.append("Window: \"\(String(title.prefix(90)))\"")
        }
        if let role = focusedElementRole, !role.isEmpty {
            let lbl = (focusedElementLabel?.isEmpty == false) ? " \"\(String(focusedElementLabel!.prefix(40)))\"" : ""
            parts.append("Focused Control: \(role)\(lbl)")
        }
        if let sel = selectedTextPreview, !sel.isEmpty {
            parts.append("Selected Text: \"\(String(sel.prefix(80)))\"")
        }
        parts.append(category.automationHint)
        return parts.joined(separator: " | ")
    }

    // MARK: App & Web-App Classification

    private static let browserBundles: Set<String> = [
        "com.google.chrome", "com.apple.safari", "company.thebrowser.browser", // Arc
        "com.brave.browser", "com.microsoft.edgemac", "org.mozilla.firefox",
        "com.operasoftware.opera", "com.vivaldi.vivaldi",
    ]

    private static let browserNames: Set<String> = [
        "google chrome", "safari", "arc", "brave browser", "microsoft edge", "firefox", "opera", "vivaldi",
    ]

    private static let knownWebSites: [(needle: String, canonical: String)] = [
        ("canva", "Canva"),
        ("figma", "Figma"),
        ("google sheets", "Google Sheets"),
        ("google docs", "Google Docs"),
        ("google slides", "Google Slides"),
        ("gmail", "Gmail"),
        ("outlook", "Outlook"),
        ("whatsapp", "WhatsApp Web"),
        ("discord", "Discord Web"),
        ("slack", "Slack Web"),
        ("notion", "Notion"),
        ("youtube", "YouTube"),
        ("github", "GitHub"),
        ("linear", "Linear"),
        ("capcut", "CapCut Web"),
    ]

    public static func inferCategory(bundleID: String, appName: String, windowTitle: String?) -> AppCategory {
        let b = bundleID.lowercased()
        let n = appName.lowercased()
        let title = (windowTitle ?? "").lowercased()

        // 1. Web browsers + embedded web-app site inference from window/tab title
        if browserBundles.contains(b) || browserNames.contains(n) || b.contains("chromium") {
            for site in knownWebSites where title.contains(site.needle) {
                if ["Gmail", "Outlook", "WhatsApp Web", "Discord Web", "Slack Web"].contains(site.canonical) {
                    return .messagingOrMail
                }
                return .browserWebApp(site: site.canonical)
            }
            return .browserWebApp(site: nil)
        }

        // 2. Creative, 3D & video editors
        let creativeKeys = ["capcut", "lvoverseas", "davinci", "blackmagic", "blender", "premiere",
                            "finalcut", "photoshop", "illustrator", "aftereffects", "figma", "canva", "obsproject", "obs"]
        if creativeKeys.contains(where: { b.contains($0) || n.contains($0) }) {
            return .videoOrCreativeEditor
        }

        // 3. Messaging, chat & email apps
        let messagingKeys = ["whatsapp", "discord", "jp.naver.line", "line", "slack", "telegram",
                             "apple.mail", "mobilesms", "messages", "zoom.us", "teams"]
        if messagingKeys.contains(where: { b.contains($0) || n == $0 }) {
            return .messagingOrMail
        }

        // 4. IDEs, code editors & terminals
        let codeKeys = ["vscode", "visual studio code", "xcode", "antigravity", "apple.terminal",
                        "iterm", "warp", "cursor", "jetbrains", "sublime"]
        if codeKeys.contains(where: { b.contains($0) || n.contains($0) }) {
            return .codeOrTerminal
        }

        // 5. Native productivity & utilities
        if !b.isEmpty || !n.isEmpty {
            return .productivityOrNative
        }
        return .unknown
    }
}
