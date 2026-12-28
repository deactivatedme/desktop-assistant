import AssistantCore
import Foundation

struct AppSettings: Codable, Equatable {
    var provider = ProviderKind.chatGPTPlan
    var models: [String: String] = [:]
    var speed = SpeedTier.standard
    var effort = ReasoningEffort.low
    var customBaseURL = "http://localhost:11434/v1"
    var customCoordinates = CoordinateSpace.pixels
    var instructions = ""
    /// Seconds without input elsewhere before work resumes. Zero waits until the user comes back.
    var takeBackAfter = 5.0

    var approvalMode = ApprovalMode.risky
    var stepLimit = 300
    var pauseOnUserInput = true

    var fullScreen = FullScreenMode.native
    var restoreWindows = false
    var showOverlay = true
    var pointerSpeed = 0.8
    var dock = BarDock.topCenter

    var speakReplies = false
    var allowServerSpeech = false
    var acknowledgedPlanUse = false

    private static let key = "settings"

    static func load() -> AppSettings {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(AppSettings.self, from: $0) } ?? AppSettings()
    }

    func save() {
        UserDefaults.standard.set(try? JSONEncoder().encode(self), forKey: Self.key)
    }

    init() {}

    /// Missing or unreadable fields fall back to their defaults, so an update never resets everything.
    init(from decoder: Decoder) throws {
        self.init()
        let values = try decoder.container(keyedBy: CodingKeys.self)
        func read<T: Decodable>(_ key: CodingKeys, _ target: inout T) { if let value = try? values.decode(T.self, forKey: key) { target = value } }
        read(.provider, &provider)
        read(.models, &models)
        read(.speed, &speed)
        read(.effort, &effort)
        read(.customBaseURL, &customBaseURL)
        read(.customCoordinates, &customCoordinates)
        read(.instructions, &instructions)
        read(.takeBackAfter, &takeBackAfter)
        read(.approvalMode, &approvalMode)
        read(.stepLimit, &stepLimit)
        read(.dock, &dock)
        read(.pauseOnUserInput, &pauseOnUserInput)
        read(.fullScreen, &fullScreen)
        read(.restoreWindows, &restoreWindows)
        read(.showOverlay, &showOverlay)
        read(.pointerSpeed, &pointerSpeed)
        read(.speakReplies, &speakReplies)
        read(.allowServerSpeech, &allowServerSpeech)
        read(.acknowledgedPlanUse, &acknowledgedPlanUse)
    }

    /// A stable, random identifier for this installation. OpenAI requires one; it contains no personal data.
    static var hostID: String {
        if let saved = UserDefaults.standard.string(forKey: "hostID") { return saved }
        let id = "urn:uuid:\(UUID().uuidString.lowercased())"
        UserDefaults.standard.set(id, forKey: "hostID")
        return id
    }
}
