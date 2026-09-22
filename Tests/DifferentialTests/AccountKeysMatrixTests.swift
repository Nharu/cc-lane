import Testing
import Foundation
@testable import CCLaneKit

/// 17키 × (absent∣null∣scalar∣object)² 제곱 행렬 — 272 케이스.
///
/// 각 키에 대해 **원본 문서의 상태 s** 와 **대상 문서의 상태 t** 를 교차시키고, 원본에서 캡처한
/// 스냅샷을 대상에 복원한 뒤 그 키가 s 로 돌아왔는지 본다. 상태 축을 넷으로 잡는 이유는 이
/// 코드베이스의 시그니처 위험이 absent 와 present-null 을 뭉개는 것이고, 스칼라와 객체를 함께
/// 넣어야 「값이 아니라 타입이 바뀌는」 이동까지 덮이기 때문이다.
///
/// 케이스를 파일로 커밋하지 않고 기준 문서에서 생성한다 — 272개 픽스처는 코퍼스의 성질을
/// 늘리지 않으면서 리뷰 표면만 키운다.
struct AccountKeysMatrixTests {
    /// 한 키가 문서에서 취할 수 있는 네 상태.
    enum KeyState: CaseIterable, CustomStringConvertible {
        case absent, null, scalar, object

        var description: String {
            switch self {
            case .absent: return "absent"
            case .null: return "null"
            case .scalar: return "scalar"
            case .object: return "object"
            }
        }

        /// 원본과 대상이 같은 상태일 때도 서로 구별되도록 값에 표식을 실는다 — 표식이 없으면
        /// 「복원이 아무것도 하지 않았다」와 「복원이 정확히 같은 값을 넣었다」가 구별되지 않는다.
        func value(tag: Int64) -> JSONValue? {
            switch self {
            case .absent:
                return nil
            case .null:
                return .null
            case .scalar:
                return .mint(tag)
            case .object:
                var obj = JSONObject()
                obj.set("tag", .mint(tag))
                return .object(obj)
            }
        }
    }

    private static let sourceTag: Int64 = 101
    private static let targetTag: Int64 = 202

    @Test func canonicalListIsWellFormed() {
        #expect(AccountKeys.canonical.count == AccountKeys.count)
        #expect(AccountKeys.isCanonicalWellFormed,
                "정규 목록이 17개·중복 없음·generation 계열 키 없음을 만족하지 않는다")
        #expect(!AccountKeys.contains(LaneGenerationWriter.laneKey),
                "레인 스코프 generation 키가 계정 목록에 있다 — 리바인드와 함께 이동하게 된다")
        #expect(!AccountKeys.contains("ccSwapGeneration"),
                "레거시 generation 키가 계정 목록에 있다 — 양보한 필드가 계정과 함께 움직인다")
    }

    /// 제곱 행렬 본체. 17 × 4 × 4 = 272 케이스.
    @Test func squareMatrixRestoresSourceState() throws {
        let base = try DifferentialFixtures.laneBaseDocument()
        var cases = 0
        for key in AccountKeys.canonical {
            for source in KeyState.allCases {
                for target in KeyState.allCases {
                    cases += 1
                    let sourceDoc = Self.document(base, key: key, state: source, tag: Self.sourceTag)
                    let targetDoc = Self.document(base, key: key, state: target, tag: Self.targetTag)
                    let restored = AccountSnapshot.capture(from: sourceDoc).restore(into: targetDoc)

                    #expect(restored.get(key) == sourceDoc.get(key),
                            "\(key): \(source)→\(target) 복원이 원본 상태를 재현하지 않았다")
                    #expect(Self.outsideAccountKeys(restored) == Self.outsideAccountKeys(targetDoc),
                            "\(key): \(source)→\(target) 복원이 17키 밖의 키를 움직였다")
                }
            }
        }
        #expect(cases == AccountKeys.count * 16, "행렬 케이스가 \(cases)개 — 272개가 아니다")
    }

    /// present-null 은 pop 이 아니라 **값**이다 — 부재로 뭉개지 않고 그대로 이동한다.
    @Test func presentNullTravelsAsAValue() throws {
        let base = try DifferentialFixtures.laneBaseDocument()
        let key = "cachedExtraUsageDisabledReason"
        let sourceDoc = Self.document(base, key: key, state: .null, tag: Self.sourceTag)
        let targetDoc = Self.document(base, key: key, state: .scalar, tag: Self.targetTag)
        let restored = AccountSnapshot.capture(from: sourceDoc).restore(into: targetDoc)
        #expect(restored.get(key) == .present(.null))
        #expect(restored.contains(key), "present-null 이 부재로 뭉개졌다")
    }

    /// absent ↔ present 는 제거/추가다.
    @Test func absenceIsRemovalNotNull() throws {
        let base = try DifferentialFixtures.laneBaseDocument()
        let key = "groveConfigCache"
        let sourceDoc = Self.document(base, key: key, state: .absent, tag: Self.sourceTag)
        let targetDoc = Self.document(base, key: key, state: .object, tag: Self.targetTag)
        let restored = AccountSnapshot.capture(from: sourceDoc).restore(into: targetDoc)
        #expect(restored.get(key) == .absent)
        #expect(!restored.contains(key), "부재가 null 로 뭉개졌다")
    }

    /// 재추가된 키는 원래 슬롯이 아니라 **꼬리**로 간다. 동결 도구의 순서 시맨틱이며 「더 똑똑한」
    /// 복원은 오히려 오라클과 갈라진다 — 고치지 말 것.
    @Test func reAddedKeyLandsAtTheTail() throws {
        let base = try DifferentialFixtures.laneBaseDocument()
        let key = "userID"
        let sourceDoc = Self.document(base, key: key, state: .scalar, tag: Self.sourceTag)
        let targetDoc = Self.document(base, key: key, state: .absent, tag: Self.targetTag)
        let restored = AccountSnapshot.capture(from: sourceDoc).restore(into: targetDoc)
        #expect(restored.keys.last == key,
                "재추가된 키가 꼬리가 아니라 \(restored.keys.firstIndex(of: key) ?? -1) 번째에 있다")
    }

    /// 17키 밖의 키와 레거시 generation 키는 전 케이스에서 바이트 동일이다.
    @Test func keysOutsideTheCanonicalListAreByteIdentical() throws {
        let base = try DifferentialFixtures.laneBaseDocument()
        let legacyKey = "ccSwapGeneration"
        for key in AccountKeys.canonical {
            for source in KeyState.allCases {
                let sourceDoc = Self.document(base, key: key, state: source, tag: Self.sourceTag)
                let restored = AccountSnapshot.capture(from: sourceDoc).restore(into: base)
                #expect(restored.get(legacyKey) == base.get(legacyKey),
                        "\(key)/\(source) 복원이 레거시 generation 키를 움직였다")
                #expect(Self.outsideAccountKeys(restored) == Self.outsideAccountKeys(base))
            }
        }
    }

    /// 스냅샷은 정규 목록 밖의 키를 싣지 않는다 — 레인 스코프 키가 계정 파일에 새지 않는다.
    @Test func snapshotCarriesOnlyCanonicalKeys() throws {
        var base = try DifferentialFixtures.laneBaseDocument()
        base = LaneGenerationWriter.write(7, into: base)
        let snapshot = AccountSnapshot.capture(from: base)
        #expect(snapshot.present.keys.allSatisfy(AccountKeys.contains))
        #expect(!snapshot.present.contains(LaneGenerationWriter.laneKey))
        #expect(!snapshot.present.contains("ccSwapGeneration"))
    }

    // MARK: - 헬퍼

    private static func document(
        _ base: JSONObject, key: String, state: KeyState, tag: Int64
    ) -> JSONObject {
        var out = base
        if let value = state.value(tag: tag) {
            out.set(key, value)
        } else {
            out.remove(key)
        }
        return out
    }

    /// 17키 밖의 (키, 값) 쌍을 순서대로. 배열 동등이 곧 「밖은 순서까지 그대로」다.
    private static func outsideAccountKeys(_ obj: JSONObject) -> [JSONObject.Entry] {
        obj.entries.filter { !AccountKeys.contains($0.key.name) }
    }
}
