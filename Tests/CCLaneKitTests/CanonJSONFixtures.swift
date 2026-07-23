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
