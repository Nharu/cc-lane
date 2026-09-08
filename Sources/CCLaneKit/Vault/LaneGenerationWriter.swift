import Foundation

/// 레인 스코프 generation 키의 유일한 writer.
///
/// **엔진이 쓰는 generation 키는 하나뿐이고, 레거시 키는 동결 도구에 양보한다.** 양보한 필드는
/// 읽지도 쓰지도 않으며, 그 이름은 이 파일 어디에도 문면으로 등장하지 않는다 — 등장하면
/// `EngineGuards` 가 이 파일의 빌드를 막는다. 거부를 허용 목록과 계열 판정으로 표현하면 그
/// 이름을 적을 이유 자체가 사라진다.
enum LaneGenerationWriter {
    /// 엔진이 쓰는 유일한 generation 키.
    static let laneKey = "ccSwapLaneGeneration"

    /// generation 계열 키인지 — 접두와 접미의 형태로 판정한다. 계열 안에서 이 엔진이 쓸 수 있는
    /// 것은 ``laneKey`` 하나뿐이고 나머지는 전부 양보한 필드다.
    static func isGenerationFamilyKey(_ name: String) -> Bool {
        name.hasPrefix("ccSwap") && name.hasSuffix("Generation")
    }

    /// 이 writer 가 넣어도 되는 키인지. **거부를 트랩이 아니라 값으로 돌려준다** — 프로덕션
    /// 경로의 단언은 프로세스를 죽이므로 테스트가 그 판정을 관측할 수 없고, 관측되지 않는 판정은
    /// 회귀했을 때 조용하다. 죽는 단언은 그대로 두되 판정 자체는 여기서 검사 가능하게 둔다.
    static func rejection(forKey name: String) -> KeyRejection? {
        if name == laneKey { return nil }
        if isGenerationFamilyKey(name) { return .cededToLegacy(name) }
        return .notAGenerationKey(name)
    }

    /// 키 거부 사유.
    enum KeyRejection: Equatable, Sendable {
        /// generation 계열이지만 레인 키가 아니다 — 동결 도구에 양보한 필드다. 한 레인만
        /// 리바인드하면서 이 필드를 건드리면 두 레인의 카운터가 갈라지고, 동결 도구는 그 뒤
        /// 모든 스왑을 거부한다.
        case cededToLegacy(String)
        /// generation 키가 아니다 — 이 writer 의 대상이 아니다.
        case notAGenerationKey(String)
    }

    /// 문서에서 레인 generation 을 읽는다. 키가 없거나 정수가 아니면 `0` 이다.
    static func laneGeneration(of document: JSONObject) -> Int64 {
        guard case .present(.number(let n)) = document.get(laneKey) else { return 0 }
        return n.int64Value ?? 0
    }

    /// 레인 generation 을 쓴 문서를 돌려준다.
    ///
    /// 키가 없으면 꼬리에 붙고 있으면 제자리에서 갱신된다 — `JSONObject` 의 삽입 시맨틱 그대로다.
    /// 다른 키는 한 바이트도 움직이지 않으며 그 사실을 사후 단언이 지킨다.
    static func write(_ generation: Int64, into document: JSONObject) -> JSONObject {
        var out = document
        set(generation, key: laneKey, in: &out)
        return out
    }

    /// 변형의 유일한 진입점. 프로덕션 경로의 런타임 단언이 여기 산다.
    private static func set(_ generation: Int64, key: String, in document: inout JSONObject) {
        precondition(
            rejection(forKey: key) == nil,
            "엔진은 레인 generation 키만 쓴다 — 요청된 키: \(key)"
        )
        let before = document.keys
        document.set(key, .mint(generation))
        let after = document.keys
        // 사후조건: 이 쓰기가 바꿀 수 있는 키 집합은 「그대로」이거나 「꼬리에 레인 키 하나
        // 추가」뿐이다. 어느 쪽도 아니면 삽입 시맨틱이 바뀐 것이고, 그 변화는 이 엔진이 무변경을
        // 약속한 나머지 바이트를 이미 움직였다는 뜻이다.
        precondition(
            after == before || after == before + [key],
            "generation 쓰기가 레인 키 추가 밖으로 키 집합을 바꿨다"
        )
    }
}
