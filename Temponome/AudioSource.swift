import Foundation

/// Where detection listens for music.
enum AudioSource: String, CaseIterable {
    case systemAudio
    case microphone

    /// Also names the matching permission in Privacy & Security.
    var title: String {
        switch self {
        case .systemAudio: return "System Audio"
        case .microphone: return "Microphone"
        }
    }
}
