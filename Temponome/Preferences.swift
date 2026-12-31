import Foundation

enum Preferences {
    private static let autoHideKey = "autoHideSeconds"
    private static let audioSourceKey = "audioSource"

    static var autoHideSeconds: Int {
        get {
            let defaults = UserDefaults.standard
            if defaults.object(forKey: autoHideKey) == nil {
                return 10
            }
            return defaults.integer(forKey: autoHideKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: autoHideKey)
        }
    }

    static var audioSource: AudioSource {
        get {
            UserDefaults.standard.string(forKey: audioSourceKey).flatMap(AudioSource.init) ?? .systemAudio
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: audioSourceKey)
        }
    }
}
