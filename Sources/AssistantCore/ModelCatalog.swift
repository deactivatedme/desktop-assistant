import Foundation

public enum ProviderKind: String, Codable, Sendable, CaseIterable, Identifiable {
    case chatGPTPlan, openAI, anthropic, gemini, devin, custom

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .chatGPTPlan: "ChatGPT plan"
        case .openAI: "OpenAI API"
        case .anthropic: "Anthropic API"
        case .gemini: "Google Gemini API"
        case .devin: "Devin API key"
        case .custom: "Custom (OpenAI-compatible)"
        }
    }

    public var needsAPIKey: Bool { self != .chatGPTPlan }
}

public enum SpeedTier: String, Codable, Sendable, CaseIterable, Identifiable {
    case standard, fast, ultrafast

    public var id: String { rawValue }
    public var title: String { rawValue.capitalized }
}

public enum ReasoningEffort: String, Codable, Sendable, CaseIterable, Identifiable {
    case low, medium, high

    public var id: String { rawValue }
    public var title: String { rawValue.capitalized }
}

public struct ModelInfo: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    /// Always contains `.standard`.
    public let speeds: [SpeedTier]
    public let note: String?

    public init(id: String, name: String, speeds: [SpeedTier] = [.standard], note: String? = nil) {
        self.id = id
        self.name = name
        self.speeds = speeds
        self.note = note
    }

    public func supports(_ speed: SpeedTier) -> Bool { speeds.contains(speed) }

    /// The fastest tier the model really offers that does not exceed the requested one.
    public func effectiveSpeed(for requested: SpeedTier) -> SpeedTier {
        supports(requested) ? requested : .standard
    }
}

/// Built-in choices, taken from each provider's public documentation on 2026-12-26.
/// ChatGPT-plan accounts replace this list with the account's own live catalog after sign-in.
public enum ModelCatalog {
    public static func builtIn(_ provider: ProviderKind) -> [ModelInfo] {
        switch provider {
        case .chatGPTPlan:
            // Speeds stay at standard until the signed-in account advertises more.
            [ModelInfo(id: "gpt-6.2-sol", name: "GPT-6.2 Sol"), ModelInfo(id: "gpt-6.1-terra", name: "GPT-6.1 Terra")]
        case .openAI:
            [
                ModelInfo(id: "gpt-6.2-sol", name: "GPT-6.2 Sol", speeds: [.standard, .fast, .ultrafast], note: "Everyday agent work"),
                ModelInfo(id: "gpt-6.1-terra", name: "GPT-6.1 Terra", speeds: [.standard, .fast], note: "Fast, precise computer use"),
                ModelInfo(id: "gpt-6.3-astra", name: "GPT-6.3 Astra", speeds: [.standard, .fast], note: "Hardest tasks"),
                ModelInfo(id: "gpt-6.2-astra", name: "GPT-6.2 Astra", speeds: [.standard, .fast, .ultrafast]),
                ModelInfo(id: "gpt-6-astra", name: "GPT-6 Astra", speeds: [.standard, .fast, .ultrafast]),
                ModelInfo(id: "gpt-6.1-sol", name: "GPT-6.1 Sol", speeds: [.standard, .fast, .ultrafast]),
                ModelInfo(id: "gpt-6-luna", name: "GPT-6 Luna", speeds: [.standard, .fast], note: "Lowest cost"),
            ]
        case .anthropic:
            [
                ModelInfo(id: "claude-sonnet-5-6", name: "Claude Sonnet 5.6", note: "Speed and intelligence"),
                ModelInfo(id: "claude-opus-5-6", name: "Claude Opus 5.6"),
                ModelInfo(id: "claude-opus-5-5", name: "Claude Opus 5.5", speeds: [.standard, .fast]),
                ModelInfo(id: "claude-fable-5-2", name: "Claude Fable 5.2", speeds: [.standard, .fast], note: "Hardest tasks"),
                ModelInfo(id: "claude-haiku-5-5", name: "Claude Haiku 5.5", note: "Lowest latency and cost"),
            ]
        case .gemini:
            [
                ModelInfo(id: "gemini-helium", name: "Gemini Helium", speeds: [.standard, .fast], note: "Fast computer use"),
                ModelInfo(id: "gemini-4-hydrogen", name: "Gemini 4 Hydrogen", speeds: [.standard, .fast]),
                ModelInfo(id: "gemini-4-neon", name: "Gemini 4 Neon", speeds: [.standard, .fast]),
                ModelInfo(id: "gemini-4-carbon", name: "Gemini 4 Carbon", speeds: [.standard, .fast]),
                ModelInfo(id: "gemini-3.8-flash", name: "Gemini 3.8 Flash", speeds: [.standard, .fast]),
            ]
        case .devin:
            // Short names always mean the newest version of that family. The account's own list replaces these.
            [ModelInfo(id: "sonnet", name: "Claude Sonnet (latest)"), ModelInfo(id: "opus", name: "Claude Opus (latest)"), ModelInfo(id: "gemini", name: "Gemini (latest)")]
        case .custom: []
        }
    }

    /// The catalog returned by `GET /v1/models` for a Sign in with ChatGPT token.
    public static func parsePlanCatalog(_ json: JSONValue) throws -> [ModelInfo] {
        guard let models = json["models"]?.arrayValue else {
            throw ProviderError(message: "ChatGPT returned an unexpected model list.", retryable: true)
        }
        return models.compactMap { model in
            guard model["visibility"]?.stringValue == "list", let slug = model["slug"]?.stringValue, !slug.isEmpty else { return nil }
            if let inputs = model["input_modalities"]?.arrayValue, !inputs.contains("image") { return nil }
            let tiers = Set((model["service_tiers"]?.arrayValue ?? []).compactMap { $0["id"]?.stringValue ?? $0.stringValue }
                + (model["additional_speed_tiers"]?.arrayValue ?? []).compactMap(\.stringValue))
            var speeds: [SpeedTier] = [.standard]
            if !tiers.isDisjoint(with: ["priority", "fast"]) { speeds.append(.fast) }
            if tiers.contains("ultrafast") { speeds.append(.ultrafast) }
            return ModelInfo(id: slug, name: model["display_name"]?.stringValue ?? slug, speeds: speeds, note: model["description"]?.stringValue)
        }
    }

    /// Keeps the curated list to what an API key can really use. An unrecognizable response keeps the full list.
    public static func available(_ provider: ProviderKind, listing: JSONValue) -> [ModelInfo] {
        let ids = Set((listing["data"]?.arrayValue ?? []).compactMap { $0["id"]?.stringValue }.map { $0.replacingOccurrences(of: "models/", with: "") })
        guard !ids.isEmpty else { return builtIn(provider) }
        if provider == .custom { return ids.sorted().map { ModelInfo(id: $0, name: $0) } }
        return builtIn(provider).filter { ids.contains($0.id) }
    }

    static func supportsOriginalDetail(_ model: String) -> Bool {
        ["gpt-6", "gpt-5.6", "gpt-5.5", "gpt-5.4"].contains { model.hasPrefix($0) }
    }
}
