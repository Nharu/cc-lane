import Foundation

/// 한 번의 `register` 와 그 plist 로 뜬 실행을 잇는 상관값.
///
/// 비밀이 아니다 — 0644 plist 와 로그에 그대로 남는다. `register` 가 기다리는 실행 줄을 새 plist 의
/// 환경으로 뜬 실행의 것으로 좁히는 데만 쓴다. 생성기는 이음매로 두어 시험이 고정값을 넣는다.
package enum PublishAgentToken {
    package typealias Generator = @Sendable () -> String

    /// 운영 생성기. 128비트를 소문자 16진 32자로 만든다.
    package static let system: Generator = {
        var generator = SystemRandomNumberGenerator()
        var text = ""
        for _ in 0..<16 {
            let byte = UInt8.random(in: .min ... .max, using: &generator)
            text += String(format: "%02x", byte)
        }
        return text
    }

    private static let length = 32

    /// `[0-9a-f]{32}` 만 받는다. 그 밖의 값은 실행 줄에서 토큰이 없는 것으로 다룬다.
    package static func isWellFormed(_ value: String?) -> Bool {
        guard let value, value.utf8.count == length else { return false }
        return value.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }
}
