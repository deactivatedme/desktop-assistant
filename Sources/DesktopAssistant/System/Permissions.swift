import AppKit
import AVFoundation
import Security
import Speech

struct Permissions: Equatable {
    var screen = false, accessibility = false, voice = false
    var canWork: Bool { screen && accessibility }

    static let statusArgument = "--permission-status"

    /// What macOS tells this process. Screen Recording can stay "off" here until the app is reopened.
    static var current: Permissions {
        Permissions(screen: CGPreflightScreenCaptureAccess(), accessibility: AXIsProcessTrusted(), voice: VoiceInput.isAllowed)
    }

    /// Asks a new copy of the app, which sees a change the running process may have missed.
    static func screenAllowedInNewProcess() async -> Bool {
        guard let executable = Bundle.main.executableURL else { return false }
        return await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = executable
            process.arguments = [statusArgument]
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus == 0) }
            do { try process.run() } catch {
                process.terminationHandler = nil
                continuation.resume(returning: false)
            }
        }
    }

    enum Service: String, CaseIterable {
        case screen = "ScreenCapture", accessibility = "Accessibility", microphone = "Microphone", speech = "SpeechRecognition"
    }

    /// Forgets this app's own entries so macOS asks again. It cannot grant anything or affect other apps.
    static func reset(_ services: [Service]) async {
        guard let bundle = Bundle.main.bundleIdentifier else { return }
        for service in services {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
                process.arguments = ["reset", service.rawValue, bundle]
                process.standardOutput = FileHandle.nullDevice
                process.terminationHandler = { _ in continuation.resume() }
                do { try process.run() } catch {
                    process.terminationHandler = nil
                    continuation.resume()
                }
            }
        }
    }

    /// Identifies this exact build, which is what macOS ties permissions to under strict matching.
    static let build: String? = {
        var code: SecCode?, staticCode: SecStaticCode?, info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code, SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, [], &info) == errSecSuccess else { return nil }
        return ((info as? [CFString: Any])?[kSecCodeInfoUnique] as? Data)?.map { String(format: "%02x", $0) }.joined()
    }()
}
