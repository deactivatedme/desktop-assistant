import Foundation

/// Short spoken commands that must work instantly, without a model round trip.
public enum VoiceCommand: Equatable, Sendable {
    case stop, pause, resume

    private static let phrases: [VoiceCommand: Set<String>] = [
        .stop: ["stop", "stop it", "stop now", "stop that", "cancel", "cancel that", "abort", "please stop", "stop stop", "stop stop stop"],
        .pause: ["pause", "wait", "hold on", "hang on", "one second", "pause please"],
        .resume: ["resume", "continue", "go on", "keep going", "carry on", "go ahead"],
    ]

    /// Only whole utterances match, so "stop the music" remains an instruction for the assistant.
    public init?(utterance: String) {
        let normalized = utterance.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: " ")
        guard let match = Self.phrases.first(where: { $0.value.contains(normalized) }) else { return nil }
        self = match.key
    }
}
