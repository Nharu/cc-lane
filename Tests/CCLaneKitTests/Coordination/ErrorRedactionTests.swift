import Testing
import Foundation
import CCLaneKit

/// 레드액션의 회귀 게이트. **두 방향을 같은 표에서 단언한다** — 한쪽만 재면 비밀 커버리지를
/// 넓히는 수정이 진단 어휘를 조용히 가리고, 그 반대도 같다.
@Suite struct ErrorRedactionTests {

    // MARK: - 비밀은 새지 않는다

    /// 커버리지 반례 3종을 **명시 arm으로** 싣는다. 앞선 코퍼스에는 단일 클래스 축이 없었으므로
    /// 그 통과는 이 축을 증언하지 않았다.
    @Test(arguments: [
        // (이름, 코퍼스, 남아 있으면 안 되는 조각)
        ("bearer 토큰", "Authorization: Bearer abcdefghijklmnop", "abcdefghijklmnop"),
        ("JSON token 필드", #"{"token":"s3cr3t-value-here"}"#, "s3cr3t-value-here"),
        ("key=value 비밀", "client_secret=hunter2hunter2", "hunter2hunter2"),
        ("base64 패딩 꼬리", "blob=QUJDREVGR0hJSktMTU5PUFFS==", "QUJDREVGR0hJSktMTU5PUFFS"),
        ("2클래스 고엔트로피 런", "value abc123def456ghi789jkl", "abc123def456ghi789jkl"),
        ("16진 다이제스트", "sha=9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08", "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08"),
        // 커버리지 반례 ① 대문자+숫자 base32
        ("대문자+숫자 base32", "otp JBSWY3DPEHPK3PXPJBSWY3DPEHPK3PXP", "JBSWY3DPEHPK3PXPJBSWY3DPEHPK3PXP"),
        // 커버리지 반례 ② 대문자 전용 32자 이상
        ("대문자 전용 런", "key ABCDEFGHIJKLMNOPQRSTUVWXYZGHIJKL", "ABCDEFGHIJKLMNOPQRSTUVWXYZGHIJKL"),
        // 커버리지 반례 ③ 숫자 없는 소문자 32자 이상
        ("소문자 전용 런", "key abcdefghijklmnopqrstuvwxyzghijkl", "abcdefghijklmnopqrstuvwxyzghijkl"),
    ])
    func secretsAreRedacted(_ arm: (name: String, corpus: String, leak: String)) {
        let redacted = ErrorRedaction.redact(arm.corpus)
        #expect(!redacted.contains(arm.leak), "\(arm.name): 비밀이 통과했다 — \(redacted)")
    }

    /// 종결된 PEM은 통째로 가려진다.
    @Test func terminatedPemIsRedactedWhole() {
        let pem = """
        -----BEGIN PRIVATE KEY-----
        MIIBVwIBADANBgkqhkiG9w0BAQEFAASCAUEwggE9AgEAAkEAyRuvLJ
        aGVsbG93b3JsZGFnYWlubm9kaWdpdHNoZXJlYXRhbGxsaW5lcw
        -----END PRIVATE KEY-----
        """
        let redacted = ErrorRedaction.redact(pem)
        #expect(redacted.contains("<redacted-pem>"))
        #expect(!redacted.contains("MIIBVwIBADAN"))
    }

    /// 종결부가 없는 PEM도 닫는다. 이 arm의 근거는 관측된 누수가 아니라 **결정성**이다 —
    /// 숫자 없는 base64 본문 라인은 문자류 요구에 걸리지 않아 1단계 패턴만으로는 축자 통과한다.
    @Test func unterminatedPemIsRedactedRegardlessOfCharacterClasses() {
        let pem = """
        -----BEGIN PRIVATE KEY-----
        aGVsbG93b3JsZG5vZGlnaXRzaGVyZWF0YWxsdGhpc2xpbmU
        """
        let redacted = ErrorRedaction.redact(pem)
        #expect(redacted.contains("<redacted-pem-unterminated>"))
        #expect(!redacted.contains("aGVsbG93b3JsZG5vZGlnaXRz"))
    }

    // MARK: - 진단 어휘는 보존된다

    /// camelCase 진단 어휘 6종은 **가려지지 않는다**. 패턴 5를 2클래스로 넓히면 이 여섯이 함께
    /// 사라진다 — 원본 패턴 5가 숫자를 요구한 것이 바로 이 어휘를 지키던 장치다.
    @Test(arguments: [
        "securitySpawnTimeout",
        "lockHeldByStuckHolder",
        "unreapableChildLockRetained",
        "droppedPreconditionMismatch",
        "rollbackRefusedLaneDrifted",
        "outputDrainTimedOut",
    ])
    func diagnosticVocabularySurvives(_ term: String) {
        let redacted = ErrorRedaction.redact("failure in \(term) while applying")
        #expect(redacted.contains(term), "진단 어휘가 가려졌다: \(redacted)")
    }

    /// UUID 상관 식별자는 보존된다. 보호 패스가 없으면 길이 하한 패턴이 통째로 삼킨다.
    @Test func uuidCorrelationIdentifiersSurvive() {
        let uuid = "550E8400-E29B-41D4-A716-446655440000"
        let redacted = ErrorRedaction.redact("request \(uuid) failed")
        #expect(redacted.contains(uuid))
    }

    /// 비밀과 UUID가 한 문자열에 있어도 각자의 처리를 받는다.
    @Test func uuidSurvivesAlongsideRedactedSecret() {
        let uuid = "550E8400-E29B-41D4-A716-446655440000"
        let redacted = ErrorRedaction.redact("id=\(uuid) token=abc123def456ghi789jkl000")
        #expect(redacted.contains(uuid))
        #expect(!redacted.contains("abc123def456ghi789jkl000"))
    }

    // MARK: - 길이

    /// 절단은 **복원 이후**에 일어난다. 순서를 뒤집으면 자리표시자가 잘린 채 남아 상관 식별자가 깨진다.
    @Test func truncationHappensAfterRestoration() {
        let filler = String(repeating: "ab ", count: 400)   // 1200자, 긴 런 없음
        let redacted = ErrorRedaction.redact(filler)
        #expect(redacted.count == ErrorRedaction.maxLength + "…(truncated)".count)
        #expect(redacted.hasSuffix("…(truncated)"))
    }

    /// 에러 서술 진입점도 같은 처리를 받는다 — 코디네이터가 쓰는 경로가 이쪽이다.
    @Test func describeAppliesSameRedaction() {
        struct Leaky: Error, CustomStringConvertible {
            var description: String { "auth failed: Bearer abcdefghijklmnop" }
        }
        #expect(!ErrorRedaction.describe(Leaky()).contains("abcdefghijklmnop"))
    }
}
