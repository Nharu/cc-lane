import Foundation
@testable import CCLaneKit

/// 골든 픽스처 로딩. `#filePath` 상대(테스트 소스 위치 기준)로 데이터 파일을 찾는다 — Swift 6
/// 언어 모드에서 `#file`은 `모듈/파일.swift` 축약 문자열이라 파일시스템 경로가 아니므로
/// `URL(fileURLWithPath:)`가 픽스처를 못 찾는다. `#filePath`는 언제나 전체 경로를 준다.
/// 골든은 `Package.swift`의 `resources:` 없이 데이터 파일로 두므로 매니페스트 편집이 없고,
/// `EngineGuards`의 swift 소스 스캔에도 비가시다.
enum CanonJSONFixtures {
    static let root: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/CanonJSON", isDirectory: true)

    static func files(in subdir: String, ext: String) -> [URL] {
        let dir = root.appendingPathComponent(subdir, isDirectory: true)
        let items = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil)) ?? []
        return items
            .filter { $0.pathExtension == ext }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    static func data(_ relativePath: String) -> Data {
        (try? Data(contentsOf: root.appendingPathComponent(relativePath))) ?? Data()
    }

    static func text(_ relativePath: String) -> String {
        String(decoding: data(relativePath), as: UTF8.self)
    }
}

/// 커밋된 픽스처 개수의 **하한**. 2026-09-08 실측값이다.
///
/// **왜 개수를 재는가.** 위 로더는 실패해도 던지지 않는다 — `files(in:ext:)` 는 빈 배열을,
/// `data(_:)` 는 빈 `Data()` 를 돌려준다. 소비자가 「비어 있지 않음」만 보면 코퍼스가 51개에서
/// 1개로 줄어도 스윕이 초록이고, 가드가 아예 없으면 0개로 줄어도 초록이다. 즉 이 스위트들이
/// 파는 바이트 충실의 증거가 조용히 사라져도 아무 신호가 없다. 개수 하한이 그 자리를 막는다.
///
/// **왜 정확 동등이 아니라 하한인가 — 축소만이 결함이기 때문이다.** 픽스처가 늘어나는 것은
/// 커버리지 증가라 정상이고 막을 이유가 없다. 잡아야 하는 사건은 코퍼스가 줄거나 사라지는
/// 한쪽 방향뿐이므로 그 방향만 막는 하한이 이 성질의 정확한 형태다.
/// **다른 자리에서 개수를 커밋할 때 생기는 소유권 교착(개수를 든 파일을 고칠 권한이 없는
/// 작업이 정당한 추가로 빨개지는 것)은 여기서 하한을 고른 이유가 아니다.** 그 교착은 여기
/// 적용되지도 않는다 — 이 상수들은 픽스처와 같은 선언 집합 안에 있어서, 픽스처를 더하는
/// 사람이 같은 커밋에서 이 파일도 고친다.
///
/// **예외 하나 — 두 모드 짝의 이름 대조만 정확 동등이다.** 짝은 어느 쪽으로 어긋나도 결함이라
/// 방향이 하나가 아니다. 그 단언은 `CanonJSONCorpusRoundTripTests` 에 있다.
enum CanonJSONFixtureCounts {
    /// `corpus/compact/*.json`
    static let compactCorpus = 51
    /// `corpus/pretty/*.json`
    static let prettyCorpus = 51
    /// `strings/*.in` (각 `.in` 은 `.out` 짝을 갖는다)
    static let stringGoldens = 64
    /// `mint-keys/*.in` (각 `.in` 은 `.compact`·`.pretty` 짝을 갖는다)
    static let mintKeyGoldens = 7
    /// `ints.tsv` 의 비어 있지 않은 행
    static let intGoldens = 33
    /// `numbers-raw.tsv` 의 비어 있지 않은 행
    static let rawNumberTokens = 21
}

/// 결정론적 시드 PRNG(SplitMix64). Foundation 기본 난수는 시드 고정이 안 되므로 재현 가능한
/// fuzzing을 위해 직접 둔다.
struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state = state &+ 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

enum RandomJSON {
    /// 가중 알파벳: 값 종류·이스케이프 알파벳·컨테이너를 등가류 대표로 심는다.
    static func value(depth: Int, _ rng: inout SeededGenerator) -> JSONValue {
        let kinds = depth >= 4 ? 4 : 6  // 깊이 상한에선 리프만
        switch Int.random(in: 0..<kinds, using: &rng) {
        case 0: return .mint(Int64.random(in: -1_000_000...1_000_000, using: &rng))
        case 1: return .string(JSONString(minting: string(&rng)))
        case 2: return .mint(Bool.random(using: &rng))
        case 3: return .null
        case 4:
            var arr: [JSONValue] = []
            for _ in 0..<Int.random(in: 0...4, using: &rng) {
                arr.append(value(depth: depth + 1, &rng))
            }
            return .array(arr)
        default:
            var obj = JSONObject()
            for _ in 0..<Int.random(in: 0...4, using: &rng) {
                obj.set("k\(Int.random(in: 0..<10_000, using: &rng))", value(depth: depth + 1, &rng))
            }
            return .object(obj)
        }
    }

    static func string(_ rng: inout SeededGenerator) -> String {
        let alphabet: [Character] = Array("abcXYZ 0/\\\"\t\n\r가café🚀")
            + ["\u{00}", "\u{01}", "\u{0b}", "\u{1f}", "\u{7f}"]
        let len = Int.random(in: 0...8, using: &rng)
        var out = ""
        for _ in 0..<len { out.append(alphabet.randomElement(using: &rng)!) }
        return out
    }
}
