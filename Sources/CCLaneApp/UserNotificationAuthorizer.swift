import Foundation
import UserNotifications

/// `NotificationAuthorizing` 의 운영 구현.
///
/// 번들 없이 실행된 프로세스에서 알림 센터를 부르면 프레임워크가 예외로 죽는다. 그래서 번들
/// 식별자가 없으면 센터를 부르지 않고 `unavailable` 을 돌려준다.
///
/// 알림에는 액션 버튼을 두지 않는다 — 이 어댑터는 카테고리를 등록하지 않는다.
struct UserNotificationAuthorizer: NotificationAuthorizing {
    func authorizationStatus() async -> NotificationAuthorization {
        guard Bundle.main.bundleIdentifier != nil else { return .unavailable }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .notDetermined: return .notDetermined
        case .denied: return .denied
        case .authorized, .provisional: return .authorized
        @unknown default: return .denied
        }
    }

    func requestAuthorization() async -> Bool {
        guard Bundle.main.bundleIdentifier != nil else { return false }
        let granted = try? await UNUserNotificationCenter.current()
            .requestAuthorization(options: [.alert, .sound])
        return granted ?? false
    }
}
