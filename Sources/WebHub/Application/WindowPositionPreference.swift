import Foundation

enum WindowPositionPreference {
    private static let key = "WebHub.rememberWindowPositions"

    static var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: key)
    }

    static func save(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: key)
    }
}
