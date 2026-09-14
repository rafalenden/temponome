import Foundation

enum Preferences {
    private static let autoHideKey = "autoHideSeconds"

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
}
