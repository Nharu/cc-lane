import Foundation

/// 계정 디렉터리 이름(`.claude-<id>`)의 `<id>` 자리에 실릴 수 있음이 **이미 검증된** 값.
///
/// ``AccountSlug`` 와 같은 값역 방식이다 — 경로를 만드는 자리마다 검사를 부르는 형태는 새
/// 진입점이 생길 때마다 다시 지켜야 하는 규율이므로, 검증을 통과할 때만 값이 존재하게 만든다.
/// 그러면 `..`·`/`·빈 문자열이 계정 디렉터리 경로에 도달하는 것은 런타임 검사가 아니라 구성
/// 불가능의 문제가 된다.
///
/// **예약어 둘을 거부한다.** `shared` 는 공유 원본(`.claude-shared`)과 같은 경로를 만들어 원본을
/// 계정 디렉터리로 다루게 하고, `cc` 는 사람이 쓰는 대화형 디렉터리(`.claude-cc`)를 가리킨다 —
/// 준비·재연결이 그 디렉터리를 만질 수 있는 경로 자체를 없애는 것이 이 거부의 요점이다. 비교는
/// 대소문자를 가리지 않는다. 기본 파일 시스템이 대소문자를 구분하지 않으므로 `Shared` 도 같은
/// 디렉터리에 착지한다.
struct AccountDirID: Hashable, Sendable {
    /// 검증을 통과한 원문.
    let rawValue: String

    /// ASCII 영숫자와 `-` 만으로 된 비어 있지 않은 문자열이고 예약어가 아닐 때만 값을 만든다.
    init?(_ rawValue: String) {
        guard !rawValue.isEmpty,
              rawValue.allSatisfy({ c in c.isASCII && (c.isLetter || c.isNumber || c == "-") }),
              !Self.reserved.contains(rawValue.lowercased())
        else { return nil }
        self.rawValue = rawValue
    }

    /// 계정 id 로 쓸 수 없는 이름. 공유 원본과 사람의 디렉터리다.
    static let reserved: Set<String> = ["shared", "cc"]
}

extension AccountDirID: CustomStringConvertible {
    var description: String { rawValue }
}
