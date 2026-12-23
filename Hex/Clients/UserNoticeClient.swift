import ComposableArchitecture
import Dependencies
import DependenciesMacros
import HexCore
import UserNotifications

/// Posts a short system notification.
@DependencyClient
struct UserNoticeClient: Sendable {
  var post: @Sendable (_ title: String, _ body: String) async -> Void
}

extension UserNoticeClient: DependencyKey {
  static let liveValue = UserNoticeClient { title, body in
    let center = UNUserNotificationCenter.current()
    do {
      guard try await center.requestAuthorization(options: [.alert, .sound]) else { return }
      let content = UNMutableNotificationContent()
      content.title = title
      content.body = body
      try await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    } catch {
      HexLog.app.error("Posting a notification failed: \(error.localizedDescription, privacy: .public)")
    }
  }

  static let testValue = UserNoticeClient { _, _ in }
}

extension DependencyValues {
  var userNotice: UserNoticeClient {
    get { self[UserNoticeClient.self] }
    set { self[UserNoticeClient.self] = newValue }
  }
}
