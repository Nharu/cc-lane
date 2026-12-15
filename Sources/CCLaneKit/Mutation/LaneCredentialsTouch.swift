import Darwin
import Foundation

// 레인 라이브 슬롯을 쓴 뒤 그 레인 설정 디렉터리의 `.credentials.json` 수정 시각을 지금으로 올린다. 떠 있는
// CC 는 요청 전 토큰 점검에서 이 파일의 수정 시각이 바뀌었을 때만 토큰 캐시를 비우고 키체인을 다시 읽는다.
// 내용은 읽지도 쓰지도 않는다.

/// 수정 시각 갱신의 결과.
enum LaneCredentialsTouchResult: Equatable, Sendable {
    /// 파일이 있어 수정 시각을 올렸다.
    case touched
    /// 파일이 그 자리에 없다. 만들지 않았다.
    case absent
    /// 그 밖의 실패. 재시도하지 않는다.
    case failed(errno: Int32)
}

protocol LaneCredentialsTouching: Sendable {
    func touch(forConfigDir configDir: String) -> LaneCredentialsTouchResult
}

/// 운영 구현. `utimes(loginCredentialsPath(forConfigDir:), nil)` 한 번만 부른다 — 미리 조회하지 않으므로
/// 조회와 갱신 사이의 경쟁이 없고, 이 호출은 파일을 만들거나 열지 않는다. 심볼릭 링크는 따라간다.
struct LaneCredentialsUtimesTouch: LaneCredentialsTouching {
    init() {}

    func touch(forConfigDir configDir: String) -> LaneCredentialsTouchResult {
        if utimes(loginCredentialsPath(forConfigDir: configDir), nil) == 0 { return .touched }
        let code = errno
        return Self.classify(errno: code)
    }

    /// 실패한 갱신의 errno 를 가른다. 경로가 없다는 뜻인 둘은 `LoginFileStatPresence` 와 같은 기준으로 없음이다.
    static func classify(errno code: Int32) -> LaneCredentialsTouchResult {
        LoginFileStatPresence.classify(errno: code) == false ? .absent : .failed(errno: code)
    }
}

/// 수정 시각 갱신과 그 감사 기록을 묶는다. 던지지 않는다 — 갱신이 실패해도 키체인 교체는 그대로 두고
/// 실패만 기록한다. 행위자는 조립 지점이 고정한다.
package struct LaneCredentialsSignal: Sendable {
    /// 감사 이벤트 이름.
    static let event = "lane_credentials_touch"

    /// 운영 구현으로 수정 시각을 올리고 주어진 감사 로그에 남기는 신호. 실행 타깃의 조립 지점이 행위자를 정해
    /// 만든다.
    package static func recording(audit: any AuditLogWriting, actor: AuditActor) -> LaneCredentialsSignal {
        LaneCredentialsSignal(touching: LaneCredentialsUtimesTouch(), audit: audit, actor: actor)
    }

    /// 아무것도 하지 않는다. 기전의 기본값이다.
    static let disabled = LaneCredentialsSignal(sink: nil)

    private struct Sink: Sendable {
        let touching: any LaneCredentialsTouching
        let audit: any AuditLogWriting
        let actor: AuditActor
    }

    private let sink: Sink?

    private init(sink: Sink?) {
        self.sink = sink
    }

    init(touching: any LaneCredentialsTouching, audit: any AuditLogWriting, actor: AuditActor) {
        self.init(sink: Sink(touching: touching, audit: audit, actor: actor))
    }

    /// 레인 라이브 슬롯 쓰기가 성공한 직후에 부른다. 토큰, 파일 내용, 경로는 기록에 싣지 않는다.
    func send(lane: LaneID, configDir: String) {
        guard let sink else { return }
        let result = sink.touching.touch(forConfigDir: configDir)
        sink.audit.append(event: Self.event, actor: sink.actor, fields: Self.fields(lane: lane, result: result))
    }

    /// 설정 디렉터리 하나의 자격을 같은 계정의 새 토큰으로 되써 넣은 직후에 부른다(사용량 수집의 토큰 갱신).
    /// 계정이 바뀌지 않으므로 레인 대신 계정 id 를 기록에 싣는다. 토큰, 파일 내용, 경로는 싣지 않는다.
    func send(configDir: String, accountID: String) {
        guard let sink else { return }
        let result = sink.touching.touch(forConfigDir: configDir)
        sink.audit.append(event: Self.event, actor: sink.actor, fields: Self.fields(accountID: accountID, result: result))
    }

    static func fields(lane: LaneID, result: LaneCredentialsTouchResult) -> [String: AuditValue] {
        outcomeFields(["lane": .string(lane.rawValue)], result: result)
    }

    static func fields(accountID: String, result: LaneCredentialsTouchResult) -> [String: AuditValue] {
        outcomeFields(["account": .string(accountID)], result: result)
    }

    private static func outcomeFields(_ subject: [String: AuditValue],
                                      result: LaneCredentialsTouchResult) -> [String: AuditValue] {
        var fields = subject
        switch result {
        case .touched:
            fields["outcome"] = .string("touched")
            fields["live_session_signal"] = .bool(true)
        case .absent:
            // 파일이 없으면 떠 있는 세션이 교체를 읽는지는 CC 의 다른 분기가 정한다. 여기서는 이 교체의
            // 수정 시각 신호를 보내지 못했다는 사실만 남긴다.
            fields["outcome"] = .string("absent")
            fields["live_session_signal"] = .bool(false)
        case .failed(let code):
            fields["outcome"] = .string("failed")
            fields["live_session_signal"] = .bool(false)
            fields["errno"] = .int(Int(code))
        }
        return fields
    }
}
