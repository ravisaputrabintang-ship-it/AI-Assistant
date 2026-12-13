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

/// What Pip observed just before an action: front app, focused field, label under the click point.
public struct ControlFacts: Sendable {
    public var frontmostIsTarget: Bool
    public var focusedIsSecure: Bool
    public var labelAtClick: String?

    public init(frontmostIsTarget: Bool, focusedIsSecure: Bool, labelAtClick: String?) {
        self.frontmostIsTarget = frontmostIsTarget
        self.focusedIsSecure = focusedIsSecure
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
        let secureStop = ControlDecision.stop("That's a password field. Please type it yourself.")
        switch a {
        case .type, .paste:
            if facts.focusedIsSecure { return secureStop }
        case .keys(let combo):
            if facts.focusedIsSecure && !Self.isSecureSafe(combo) { return secureStop }
            if ControlRules.riskyShortcuts.contains(combo) {
                return .askUser("This shortcut can close or delete things: \(combo)")
            }
        case .click:
            if let label = facts.labelAtClick, ControlRules.isRiskyLabel(label) {
                return .askUser("This looks like a \"\(label)\" button.")
            }
        default:
            break
        }
        if lastTwo.count == 2, lastTwo.allSatisfy({ $0 == a }) { return .askUser("I'm repeating the same step.") }
        return .perform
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
