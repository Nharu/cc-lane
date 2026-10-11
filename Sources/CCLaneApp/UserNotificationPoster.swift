import Foundation
import UserNotifications

/// `NotificationPosting` 의 운영 구현.
///
/// 번들 없이 실행된 프로세스에서 알림 센터를 부르면 프레임워크가 예외로 죽는다. 그래서 번들
/// 식별자가 없으면 게시하지 않는다. 권한 판정은 게이트가 하고, 이 어댑터는 받은 것을 그대로 올린다.
struct UserNotificationPoster: NotificationPosting {
    func post(_ content: NotificationContent) async {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let body = UNMutableNotificationContent()
        body.title = content.title
        body.body = content.body
        let request = UNNotificationRequest(identifier: content.identifier, content: body, trigger: nil)
        // 게시 실패는 되돌릴 것이 없고, 원장이 이미 알린 사건으로 적었으므로 다시 띄우지 않는다.
        try? await UNUserNotificationCenter.current().add(request)
    }
}
