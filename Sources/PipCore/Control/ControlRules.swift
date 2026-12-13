import Foundation

/// Safety rules enforced in Pip's own code before every action, whatever the model says.
public enum ControlRules {
    public static let riskyShortcuts: Set<KeyCombo> = {
        let combos = ["cmd+q", "cmd+w", "cmd+option+w", "cmd+shift+w", "cmd+delete", "cmd+shift+delete",
                      "cmd+option+escape", "cmd+shift+q", "cmd+option+shift+q", "ctrl+cmd+q", "cmd+return"]
        return Set(combos.compactMap(KeyCombo.parse))
    }()

    public static let riskyWords: [String] = [
        "send", "delete", "remove", "submit", "buy", "pay", "purchase", "order", "checkout", "post",
        "publish", "share", "sign out", "log out", "trash", "discard",
        "kirim", "hapus", "beli", "bayar", "pesan", "bagikan", "terbitkan", "keluar",
        "送信", "削除", "購入", "共有",
    ]

    /// Case-insensitive. Latin words and phrases match whole words ("Sender name" is fine, "Sign out" is not);
    /// CJK words match anywhere in the label.
    public static func isRiskyLabel(_ s: String) -> Bool {
        let label = s.lowercased()
        let tokens = label.split(whereSeparator: { !($0.isLetter || $0.isNumber) }).map(String.init)
        for word in riskyWords {
            if word.unicodeScalars.contains(where: { !$0.isASCII }) {
                if label.contains(word) { return true }
                continue
            }
            let phrase = word.split(separator: " ").map(String.init)
            guard !phrase.isEmpty, tokens.count >= phrase.count else { continue }
            for start in 0...(tokens.count - phrase.count)
            where Array(tokens[start..<start + phrase.count]) == phrase {
                return true
            }
        }
        return false
    }
}

/// What Pip could tell about the focused field. Anything but `.notSecure` stops typing, each with its own words.
public enum FocusSecurity: Equatable, Sendable {
    case notSecure
    /// Accessibility positively shows a secure text field.
    case passwordField
    /// Secure event input is on (a browser keeps it on while a password box stays selected), AX shows no password field.
    case secureInputOn
    /// Reading the focused element failed, so Pip can't tell.
    case unknown
}

extension ControlRules {
    /// What Pip shows and says when typing is stopped for `focus`; nil for `.notSecure`.
    public static func secureMessage(_ focus: FocusSecurity) -> String? {
        switch focus {
        case .notSecure: return nil
        case .passwordField: return "That's a password field. Please type it yourself."
        case .secureInputOn: return "Secure typing is on, so a password box may be selected somewhere. Click out of it, then ask me again."
        case .unknown: return "I couldn't check which field is selected, so I stopped to be safe."
        }
    }
}

/// What Pip observed just before an action: front app, focused field, label under the click point.
public struct ControlFacts: Sendable {
    public var frontmostIsTarget: Bool
    public var focus: FocusSecurity
    public var labelAtClick: String?

    public init(frontmostIsTarget: Bool, focus: FocusSecurity, labelAtClick: String?) {
        self.frontmostIsTarget = frontmostIsTarget
        self.focus = focus
        self.labelAtClick = labelAtClick
    }
}

public enum ControlDecision: Equatable, Sendable {
    case perform
    case askUser(String)
    case stop(String)
    case finish(String)
}

/// Counts performed actions and decides whether the next one may run.
public struct ControlRun: Sendable {
    public static let maxActions = 25

    public private(set) var performed: Int = 0
    public private(set) var isStopped: Bool = false
    private var lastTwo: [ControlAction] = []

    public init() {}

    public func check(_ a: ControlAction, facts: ControlFacts) -> ControlDecision {
        if isStopped { return .stop("stopped") }
        if case .done(let summary) = a { return .finish(summary) }
        if performed >= Self.maxActions { return .stop("I reached \(Self.maxActions) actions and stopped.") }
        if case .ask(let reason) = a { return .askUser(reason) }
        if !facts.frontmostIsTarget { return .askUser("Another app is in front.") }
        let secureStop = ControlRules.secureMessage(facts.focus).map(ControlDecision.stop)
        switch a {
        case .type, .paste:
            if let secureStop { return secureStop }
        case .keys(let combo):
            if let secureStop, !Self.isSecureSafe(combo) { return secureStop }
            if ControlRules.riskyShortcuts.contains(combo) {
                return .askUser("This shortcut can close or delete things: \(combo)")
            }
        case .click(_, _, let target):
            if let label = facts.labelAtClick, ControlRules.isRiskyLabel(label) {
                return .askUser("This looks like a \"\(label)\" button.")
            }
            // Chrome's page labels are often unreadable by Accessibility, so the model's own name counts too.
            if let target, ControlRules.isRiskyLabel(target) {
                return .askUser("I'm about to click \"\(target)\".")
            }
        default:
            break
        }
        if lastTwo.count == 2, lastTwo.allSatisfy({ Self.sameStep($0, a) }) { return .askUser("I'm repeating the same step.") }
        return .perform
    }

    /// Equal actions; clicks compare by point only, the model's `target` wording may differ.
    private static func sameStep(_ x: ControlAction, _ y: ControlAction) -> Bool {
        if case .click(let a, let b, _) = x, case .click(let c, let d, _) = y { return a == c && b == d }
        return x == y
    }

    /// Keys that move focus without entering text: tab, escape and arrows (no modifiers), or shift+tab.
    private static func isSecureSafe(_ c: KeyCombo) -> Bool {
        if c.modifiers.isEmpty { return ["tab", "escape", "left", "right", "up", "down"].contains(c.key) }
        return c.modifiers == [.shift] && c.key == "tab"
    }

    /// Call after performing an action (also after the user approved an `askUser`).
    public mutating func recordPerformed(_ a: ControlAction) {
        performed += 1
        lastTwo.append(a)
        if lastTwo.count > 2 { lastTwo.removeFirst() }
    }

    public mutating func stop() { isStopped = true }
}
