import Foundation

public enum ApprovalMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case everyStep, risky, modelDecides

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .everyStep: "Ask before every step"
        case .risky: "Ask before risky steps"
        case .modelDecides: "Let the model decide when to ask"
        }
    }
}

/// What the app itself can observe about the target of an action, independent of the model's claims.
public struct ActionContext: Sendable, Equatable {
    public var bundleID: String
    public var appName: String
    public var windowTitle: String
    /// Label and role of the control under the pointer.
    public var targetLabel: String
    public var targetRole: String
    public var focusIsSecure: Bool

    public init(bundleID: String = "", appName: String = "", windowTitle: String = "", targetLabel: String = "", targetRole: String = "", focusIsSecure: Bool = false) {
        self.bundleID = bundleID
        self.appName = appName
        self.windowTitle = windowTitle
        self.targetLabel = targetLabel
        self.targetRole = targetRole
        self.focusIsSecure = focusIsSecure
    }
}

public enum SafetyVerdict: Sendable, Equatable {
    case allow
    case confirm(String)
    case refuse(String)
}

/// A local backstop to the model's own judgement. It is heuristic: it catches labelled controls and known apps,
/// not every possible way to cause a side effect.
public enum SafetyPolicy {
    private static let moneyWords = [
        "buy", "buy now", "pay", "pay now", "purchase", "place order", "place your order", "checkout", "check out", "proceed to checkout",
        "subscribe", "start trial", "start free trial", "try for free", "try free", "donate", "send money", "transfer", "confirm payment", "upgrade", "upgrade plan", "bid", "place bid",
    ]
    private static let riskyWords = [
        "send", "send now", "send message", "reply all", "post", "publish", "tweet", "share", "submit", "delete", "delete forever", "erase", "remove", "empty trash",
        "empty bin", "move to trash", "move to bin", "discard", "don't save", "install", "uninstall", "allow", "always allow", "authorize", "grant access", "approve", "merge", "deploy",
        "confirm", "sign", "accept", "agree", "unsubscribe", "deactivate", "reset", "restore", "format", "log out", "sign out", "shut down", "restart", "revoke", "invite",
    ]
    private static let clickableRoles: Set<String> = ["AXButton", "AXMenuItem", "AXLink", "AXMenuButton", "AXPopUpButton", ""]

    /// Return sends a message or runs a command in these apps.
    private static let messagingApps: Set<String> = [
        "com.apple.MobileSMS", "com.tinyspeck.slackmacgap", "com.hnc.Discord", "net.whatsapp.WhatsApp", "ru.keepcoder.Telegram", "org.whispersystems.signal-desktop",
        "com.microsoft.teams2", "com.facebook.archon", "us.zoom.xos",
    ]
    private static let terminals: Set<String> = [
        "com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable", "com.mitchellh.ghostty", "net.kovidgoyal.kitty", "org.alacritty", "com.github.wez.wezterm", "com.apple.ScriptEditor2",
    ]
    private static let sensitiveSettings = ["privacy", "security", "password", "users & groups", "touch id", "vpn", "network", "sharing", "firewall", "filevault", "profiles", "wallet", "apple account", "internet accounts", "login items"]

    public static func assess(_ action: ComputerAction, context: ActionContext, mode: ApprovalMode) -> SafetyVerdict {
        if case .type = action, context.focusIsSecure {
            return .refuse("The focused field is a password field. The app never types into password fields; ask the user to fill it in.")
        }
        if let reason = moneyReason(action, context) { return .confirm(reason) }
        switch mode {
        case .modelDecides: return .allow
        case .everyStep: return action.changesScreen ? .confirm(describe(action, context)) : .allow
        case .risky: return riskReason(action, context).map(SafetyVerdict.confirm) ?? .allow
        }
    }

    private static func moneyReason(_ action: ComputerAction, _ context: ActionContext) -> String? {
        guard case .click = action, clickableRoles.contains(context.targetRole), matches(context.targetLabel, moneyWords) else { return nil }
        return "\(describe(action, context)). This may cost money or start a subscription."
    }

    private static func riskReason(_ action: ComputerAction, _ context: ActionContext) -> String? {
        switch action {
        case .click:
            if clickableRoles.contains(context.targetRole), matches(context.targetLabel, riskyWords) { return describe(action, context) }
            if context.bundleID == "com.apple.systempreferences", !["AXRow", "AXCell", "AXStaticText", "AXOutline"].contains(context.targetRole),
               sensitiveSettings.contains(where: context.windowTitle.lowercased().contains) {
                return "\(describe(action, context)). This can change a security or account setting."
            }
        case .key(let chord, _):
            let submits = chord.key == "return"
            if submits, terminals.contains(context.bundleID) { return "Run the command typed in \(context.appName)" }
            if submits, !chord.modifiers.contains(.shift), messagingApps.contains(context.bundleID) { return "Send the message in \(context.appName)" }
            if context.bundleID == "com.apple.mail", chord.key == "d", chord.modifiers == [.command, .shift] { return "Send the email in Mail" }
            if chord.key == "delete", chord.modifiers.contains(.command), context.bundleID == "com.apple.finder" { return "Move the selected Finder items to the Trash" }
        case .type(let text):
            if text.contains(where: \.isNewline) {
                if terminals.contains(context.bundleID) { return "Type and run a command in \(context.appName)" }
                if messagingApps.contains(context.bundleID) { return "Type and send a message in \(context.appName)" }
            }
        case .drag:
            if context.bundleID == "com.apple.dock" { return describe(action, context) }
        default: break
        }
        return nil
    }

    private static func describe(_ action: ComputerAction, _ context: ActionContext) -> String {
        let target = context.targetLabel.isEmpty || action.point == nil ? "" : " “\(context.targetLabel.prefix(60))”"
        let place: String = switch action {
        case .openApp, .openURL, .watch: ""
        default: context.appName.isEmpty ? "" : " in \(context.appName)"
        }
        return action.summary + target + place
    }

    /// Whole-label or leading-phrase match: "Send" and "Send to Alex" match, "Resend settings help" does not.
    private static func matches(_ label: String, _ words: [String]) -> Bool {
        let normalized = label.lowercased().replacingOccurrences(of: "’", with: "'")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.init(charactersIn: ".…!")))
        guard !normalized.isEmpty, normalized.count <= 80 else { return false }
        return words.contains { normalized == $0 || normalized.hasPrefix($0 + " ") }
    }
}
