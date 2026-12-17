import Foundation

enum StorageIssueReporter {
    static let didReportIssue = Notification.Name("WebHub.storageIssue")

    static func report(_ message: String, error: Error) {
        NSLog("WebHub: %@ %@", message, error.localizedDescription)
        NotificationCenter.default.post(
            name: didReportIssue,
            object: nil,
            userInfo: ["message": message, "error": error]
        )
    }
}
