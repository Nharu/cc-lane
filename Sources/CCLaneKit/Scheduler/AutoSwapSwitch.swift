import Foundation

/// 자동 스왑 스위치를 해석할 수 없는 사유. 어느 경우에도 자동 스왑은 꺼짐으로 다룬다.
package enum AutoSwapProblem: String, Equatable, Sendable {
    /// 파일은 있으나 JSON 객체가 아니다.
    case notAJSONObject = "not_a_json_object"
    /// `autoSwap` 이 객체가 아니다.
    case autoSwapNotAnObject = "auto_swap_not_an_object"
    /// `autoSwap.enabled` 가 불리언이 아니다. 숫자 `1`/`0` 도 여기다.
    case enabledNotABool = "enabled_not_a_bool"
    case readFailed = "read_failed"
}

/// 자동 스왑 스위치의 판독 결과.
package enum AutoSwapSetting: Equatable, Sendable {
    case enabled
    case disabled
    /// 해석할 수 없다. 꺼짐이고 설정 문제로 보인다.
    case invalid(AutoSwapProblem)

    package var isEnabled: Bool { self == .enabled }
}

/// 정책 설정 파일의 최상위 `autoSwap` 객체 해석기.
///
/// 해석은 「기본 켜짐」이다 — 파일이 없거나 `autoSwap` 이나 `enabled` 키가 없으면 켜짐이고, 명시적
/// `false` 만 끈다. 객체가 아니거나 형태가 틀리거나(`1`/`0` 포함) 읽지 못하면 꺼짐에 설정 문제다.
/// 차용 스위치(명시적 `true` 만 켜짐)와 극성이 반대다.
///
/// 읽기만 한다. 쓰기는 앱의 설정 문서가 모르는 키를 보존하므로 이 키도 그대로 남는다.
package struct AutoSwapSwitch: Sendable {
    package let file: URL

    static let key = "autoSwap"
    static let enabledKey = "enabled"

    package init(file: URL) {
        self.file = file
    }

    /// 매번 디스크에서 새로 읽는다.
    package func read() -> AutoSwapSetting {
        let data: Data?
        do {
            data = try StoreIO.readData(at: file)
        } catch {
            return .invalid(.readFailed)
        }
        guard let data else { return .enabled }
        return Self.setting(data)
    }

    /// 이미 읽은 바이트를 해석한다. 앱의 설정 문서가 한 번 읽은 바이트로 같은 판정을 내는 자리다.
    package static func setting(_ data: Data) -> AutoSwapSetting {
        guard case .object(let root)? = try? CanonJSON.parse(data) else { return .invalid(.notAJSONObject) }
        let autoSwap: JSONObject
        switch root.get(key) {
        case .absent: return .enabled
        case .present(.object(let object)): autoSwap = object
        case .present: return .invalid(.autoSwapNotAnObject)
        }
        switch autoSwap.get(enabledKey) {
        case .absent: return .enabled
        case .present(.bool(let enabled)): return enabled ? .enabled : .disabled
        case .present: return .invalid(.enabledNotABool)
        }
    }
}
