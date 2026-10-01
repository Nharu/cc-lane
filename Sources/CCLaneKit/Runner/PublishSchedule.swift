/// 주기 발행의 주기.
///
/// 값은 한 곳에만 둔다. plist 의 `StartInterval`, `usage publish` 가 만드는 발행기의 `publish_interval_s`,
/// `register` 의 봉투 확인, `status` 의 어긋남 검사가 모두 이 값을 읽는다. 판독기는 봉투의
/// `publish_interval_s` 의 세 배를 낡음 문턱으로 쓰므로, 주기를 봉투와 따로 바꾸면 낡음 판정이 깜박인다.
package enum PublishSchedule {
    package static let intervalSeconds: Int64 = 60
}
