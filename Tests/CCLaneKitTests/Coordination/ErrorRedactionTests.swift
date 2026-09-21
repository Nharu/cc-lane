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

    /// **값 문자류의 네 구멍.** 넷 다 「패턴이 값 자리를 겨냥하는데 그 자리의 문자 분포를 좁게
    /// 잡았다」는 한 계급이고, 앞선 코퍼스는 값이 전부 공백 없는 단일 토큰이라 그 축을 비워 두었다.
    /// 각 arm 은 대응하는 패턴 하나를 되돌리면 홀로 빨개진다.
    @Test(arguments: [
        // (이름, 코퍼스, 남아 있으면 안 되는 조각)
        // 값이 첫 공백에서 끊겨 네 단어 중 세 단어가 남던 자리. keychain 패스프레이즈는 공백을 담는다.
        ("공백 포함 값", "passphrase: correct horse battery staple", "battery staple"),
        ("따옴표로 감싼 공백 포함 값", "password=\"correct horse\"", "correct horse"),
        // 어근 뒤에 구분자로 마디가 붙은 키. 옛 열거는 어근 뒤에 곧바로 `:`·`=` 를 요구했다.
        ("접두 복합 키", "secret_key = \"hunter2\"", "hunter2"),
        ("접두 복합 키 + 공백 포함 값", "vault_passphrase: my long phrase", "long phrase"),
        // URL 기본 인증. 비밀번호가 어느 키 이름 뒤에도 오지 않아 키=값 패턴이 닿지 못하던 자리.
        ("URL 기본 인증", "https://svc:hunter2@example.com/callback", "hunter2"),
        ("URL 기본 인증 + UUID 비밀번호", "https://svc:550e8400-e29b-41d4-a716-446655440000@h.example/x",
         "550e8400-e29b-41d4-a716-446655440000"),
        // 헤더 값. base64 꼬리 패턴의 16자 하한에 못 미치는 짧은 페이로드.
        ("짧은 Basic 값", "Authorization: Basic YWxhZGRpbg==", "YWxhZGRpbg"),
        ("Proxy-Authorization", "Proxy-Authorization: Basic YWJjZA==", "YWJjZA"),
        ("헤더 안 사설 스킴", "authorization = Token abcd1234efgh", "abcd1234efgh"),
    ])
    func valueShapesWithSpacesCompoundKeysAndUrlsAreRedacted(
        _ arm: (name: String, corpus: String, leak: String)
    ) {
        let redacted = ErrorRedaction.redact(arm.corpus)
        #expect(!redacted.contains(arm.leak), "\(arm.name): 비밀이 통과했다 — \(redacted)")
        #expect(redacted.contains("<redacted>"), "\(arm.name): 가려진 자리가 없다 — \(redacted)")
    }

    /// **낙타 표기 비밀 키.** 이 축이 비어 있는 동안 `secretKey`·`privateKey` 가 원문으로 나갔고,
    /// 그것을 정당화한 주석의 근거 셋이 뒤에 전부 반증됐다 — 구별 수단이 있었고(마지막 마디),
    /// 「camelCase 미지원」서술이 자기 코드와 달랐으며(아래 넷은 이 가지 없이도 이미 가려졌다),
    /// 회피 사유로 든 거짓 양성을 스네이크 철자에서는 이미 감수하고 있었다.
    ///
    /// 각 arm 은 키 부분의 camelCase 가지를 지우면 홀로 빨개진다.
    @Test(arguments: [
        // (이름, 코퍼스, 남아 있으면 안 되는 조각)
        // 이 가지가 없으면 새던 둘. 어근 `key` 가 어휘 목록에 `api[_-]?key` 로만 실려 있었다.
        ("secretKey", "secretKey = hunter2", "hunter2"),
        ("privateKey", "privateKey: hunter2", "hunter2"),
        ("JSON secretKey", #"{"secretKey":"hunter2"}"#, "hunter2"),
        // 이 넷은 가지 없이도 가려졌다 — 「camelCase 미지원이 의도」가 거짓이었다는 증인이다.
        ("apiKey", "apiKey = hunter2", "hunter2"),
        ("accessToken", "accessToken = hunter2", "hunter2"),
        ("clientSecret", "clientSecret = hunter2", "hunter2"),
        ("sessionSecret", "sessionSecret = hunter2", "hunter2"),
        // 마지막 마디 술어가 어휘 목록의 우연이 아니라 규칙임을 재는 자리.
        ("vaultCredential", "vaultCredential = hunter2", "hunter2"),
        ("sessionPassword", "sessionPassword: hunter2", "hunter2"),
        // 두문자 마디가 앞에 오는 철자. `[A-Z][A-Z0-9]+` 가지가 없으면 이것만 샌다.
        ("APIKey", "APIKey = hunter2", "hunter2"),
    ])
    func camelCaseSecretKeysAreRedacted(_ arm: (name: String, corpus: String, leak: String)) {
        let redacted = ErrorRedaction.redact(arm.corpus)
        #expect(!redacted.contains(arm.leak), "\(arm.name): 낙타 표기 비밀 키가 통과했다 — \(redacted)")
        #expect(redacted.contains("<redacted>"), "\(arm.name): 가려진 자리가 없다 — \(redacted)")
    }

    /// **스네이크 표기 짝.** 위 낙타 표기 표의 각 행을 구분자 철자로 옮긴 것과, 어근 `key`·
    /// `credential` 이 구분자 가지 어휘에 없어 새던 자격 증명 이름을 함께 싣는다. 두 표기의 커버리지가
    /// 다시 어긋나면 이 표가 먼저 빨개진다.
    @Test(arguments: [
        // (이름, 코퍼스, 남아 있으면 안 되는 조각)
        ("secret_key", "secret_key = hunter2", "hunter2"),
        ("private_key", "private_key: hunter2", "hunter2"),
        ("JSON secret_key", #"{"secret_key":"hunter2"}"#, "hunter2"),
        ("api_key", "api_key = hunter2", "hunter2"),
        ("access_token", "access_token = hunter2", "hunter2"),
        ("client_secret", "client_secret = hunter2", "hunter2"),
        ("session_secret", "session_secret = hunter2", "hunter2"),
        ("vault_credential", "vault_credential = hunter2", "hunter2"),
        ("session_password", "session_password: hunter2", "hunter2"),
        ("API_KEY", "API_KEY = hunter2", "hunter2"),
        // 어근이 구분자 가지 어휘에 없어 원문으로 나가던 자격 증명 이름들.
        ("ssh_key", "ssh_key=hunter2", "hunter2"),
        ("signing_key", "signing_key: hunter2", "hunter2"),
        ("vault_credentials", "vault_credentials = hunter2", "hunter2"),
        // 값이 대문자+숫자 20자라 고엔트로피 런 패턴(소문자 요구)에도 걸리지 않는다 — 키 이름만이 잡는다.
        ("aws_access_key_id", "aws_access_key_id=AKIAIOSFODNN7EXAMPLE", "AKIAIOSFODNN7EXAMPLE"),
    ])
    func snakeCaseSecretKeysAreRedacted(_ arm: (name: String, corpus: String, leak: String)) {
        let redacted = ErrorRedaction.redact(arm.corpus)
        #expect(!redacted.contains(arm.leak), "\(arm.name): 스네이크 표기 비밀 키가 통과했다 — \(redacted)")
        #expect(redacted.contains("<redacted>"), "\(arm.name): 가려진 자리가 없다 — \(redacted)")
    }

    /// **낙타 표기를 열면서 무엇을 보존하는지가 이 가지의 계약이다.** 어근을 `(?-i:…)` 로
    /// 감싸지 않으면 소문자 `key` 로 끝나는 평범한 단어가 함께 가려지고, 마지막 마디가 아니라
    /// 아무 마디나 보면 진단 키가 함께 가려진다. 두 축을 각각 재는 arm 을 나란히 싣는다.
    @Test(arguments: [
        // 마지막 마디가 비밀 어근이 아닌 진단 키 — 어근이 앞 마디에 있다.
        "tokenCount = 5",
        "refreshTokenExpiresAt: 2026-09-30",
        "tokenExpiry = 30",
        "secretRotatedAt: 2026-09-30",
        "keyCount = 3",
        "tokenizer: swift",
        // 스네이크 가지의 `key` 어근은 구분자로 이어진 앞 마디를 요구한다 — 맨 `key` 로 시작하는 키는 남는다.
        "key_count = 3",
        // 소문자 `key`·`token` 으로 끝나는 평범한 단어 — 대소문자 구분이 이 부류를 막는다.
        "monkey: banana",
        "donkey = grey",
        "turnkey: yes",
    ])
    func camelCaseDiagnosticKeysSurvive(_ corpus: String) {
        let redacted = ErrorRedaction.redact(corpus)
        #expect(redacted == corpus, "진단 키가 가려졌다 — \(redacted)")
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

    /// **넓힌 네 패턴이 비밀 아닌 값을 가리지 않는다.** 각 arm 은 넓힐 때 실제로 검토하고 기각한
    /// 더 넓은 형태 하나에 대응하며, 그 형태를 택했다면 홀로 빨개진다 — 실측으로 확인했다.
    /// 레드액션이 넓기만 하면 감사 로그가 쓸모없어지므로, 커버리지와 이 방향은 같은 무게로 잰다.
    @Test(arguments: [
        // (이름, 코퍼스, 사라지면 안 되는 조각)
        // camelCase 를 **아무 마디나** 보는 형태로 넓혔다면 이 둘이 가려진다. 선을 긋는 것은
        // 구분자 요구가 아니라 **마지막 마디** 술어다 — 두 키 다 어근이 앞 마디에 있다.
        // (앞 판본의 이 주석은 「구분자를 요구하는 것이 그 선」이라고 적었고, 그 서술은
        //  camelCase 를 아예 열지 않는다는 전제 위에 있었는데 그 전제가 반증됐다.)
        ("camelCase 진단 키", "tokenCount = 5", "tokenCount = 5"),
        ("camelCase 진단 키 2", "refreshTokenExpiresAt: 2026-09-30", "refreshTokenExpiresAt: 2026-09-30"),
        // 짧은 헤더 값을 스킴 열거(`bearer|basic`)로 넓혔다면 이 둘이 가려진다. 헤더 이름에
        // 앵커하면 매치 자리가 헤더 값으로 한정돼 산문과 챌린지 헤더에 닿지 않는다.
        ("산문 속 Basic", "Basic authentication required by host", "Basic authentication required"),
        ("챌린지 헤더의 realm", "WWW-Authenticate: Basic realm=cc", "realm=cc"),
        // 짧은 헤더 값을 base64 꼬리의 전역 하한을 낮춰 잡았다면 이 둘이 가려진다.
        ("짧은 base64 조각", "ver=v2 sha=abcd12==", "abcd12=="),
        ("등호로 끝나는 진단 키", "lane=cc generation=7", "lane=cc generation=7"),
        // URL 패턴이 `://` 를 요구하지 않았다면 ssh 리모트의 사용자 이름 자리가 가려진다.
        ("ssh 리모트", "git@github.com:Nharu/cc-lane.git", "git@github.com:Nharu/cc-lane.git"),
    ])
    func nonSecretValuesSurviveTheWidenedPatterns(
        _ arm: (name: String, corpus: String, keep: String)
    ) {
        let redacted = ErrorRedaction.redact(arm.corpus)
        #expect(redacted.contains(arm.keep), "\(arm.name): 비밀이 아닌 값이 가려졌다 — \(redacted)")
    }

    /// UUID 상관 식별자는 보존된다. 보호 패스가 없으면 길이 하한 패턴이 통째로 삼킨다.
    @Test func uuidCorrelationIdentifiersSurvive() {
        let uuid = "550E8400-E29B-41D4-A716-446655440000"
        let redacted = ErrorRedaction.redact("request \(uuid) failed")
        #expect(redacted.contains(uuid))
    }

    /// 문장 끝의 상관 식별자도 보존된다. `.`은 어느 런 패턴의 문자류에도 없어 UUID를 더 긴 토큰의
    /// 일부로 만들지 않으므로, 보호 패스의 경계 조건이 이 자리를 막아서는 안 된다.
    @Test func uuidAtSentenceEndSurvives() {
        let uuid = "550e8400-e29b-41d4-a716-446655440000"
        let redacted = ErrorRedaction.redact("request failed for \(uuid).")
        #expect(redacted.contains(uuid))
    }

    /// 비밀과 UUID가 한 문자열에 있어도 각자의 처리를 받는다.
    @Test func uuidSurvivesAlongsideRedactedSecret() {
        let uuid = "550E8400-E29B-41D4-A716-446655440000"
        let redacted = ErrorRedaction.redact("id=\(uuid) token=abc123def456ghi789jkl000")
        #expect(redacted.contains(uuid))
        #expect(!redacted.contains("abc123def456ghi789jkl000"))
    }

    // MARK: - 보호 대상이 비밀의 자리에 오는 교차곱

    /// **UUID 형상 토큰이 비밀의 자리에 있으면 가려진다.**
    ///
    /// 앞선 코퍼스는 「UUID는 보존된다」와 「비밀은 가려진다」를 각각 쟀을 뿐 **두 축이 만나는 칸을
    /// 비워 두었다.** 그래서 UUID 보호 패스가 값 위치를 겨냥한 패턴을 무력화하는 회귀
    /// (`Authorization: Bearer <UUID>`가 한 글자도 바뀌지 않는다)를 통과시켰다. 자리표시자의
    /// 문자류가 다시 패턴 2의 값 문자류 밖으로 나가면 이 칸이 먼저 빨개진다.
    @Test(arguments: [
        // (이름, 코퍼스, 남아 있으면 안 되는 조각)
        ("Bearer 뒤의 맨 UUID", "Authorization: Bearer 550e8400-e29b-41d4-a716-446655440000",
         "550e8400-e29b-41d4-a716-446655440000"),
        ("Bearer 뒤의 접두 붙은 UUID", "Authorization: Bearer sk-550e8400-e29b-41d4-a716-446655440000",
         "550e8400-e29b-41d4-a716-446655440000"),
        ("대문자 UUID + 소문자 bearer", "authorization: bearer 550E8400-E29B-41D4-A716-446655440000",
         "550E8400-E29B-41D4-A716-446655440000"),
        ("key=value 자리의 UUID", "token=550e8400-e29b-41d4-a716-446655440000",
         "550e8400-e29b-41d4-a716-446655440000"),
        ("JSON 값 자리의 UUID", #"{"access_token":"550e8400-e29b-41d4-a716-446655440000"}"#,
         "550e8400-e29b-41d4-a716-446655440000"),
        // UUID를 **포함한** 고엔트로피 토큰. 보호 패스가 이 UUID에 자리표시자를 끼우면 런이 짧은
        // 조각으로 갈라져 어느 길이 패턴에도 닿지 않고, 복원이 토큰 전체를 원문으로 되돌린다.
        ("접두·접미 붙은 UUID 토큰", "credential sk_live_550e8400-e29b-41d4-a716-446655440000_abcdef",
         "550e8400-e29b-41d4-a716-446655440000"),
        ("접두만 붙은 UUID 토큰", "credential sk_live_550e8400-e29b-41d4-a716-446655440000",
         "550e8400-e29b-41d4-a716-446655440000"),
        ("접미만 붙은 UUID 토큰", "credential 550e8400-e29b-41d4-a716-446655440000_abcdef",
         "550e8400-e29b-41d4-a716-446655440000"),
    ])
    func uuidShapedSecretsAreRedacted(_ arm: (name: String, corpus: String, leak: String)) {
        let redacted = ErrorRedaction.redact(arm.corpus)
        #expect(!redacted.contains(arm.leak), "\(arm.name): UUID 형상 비밀이 통과했다 — \(redacted)")
        #expect(redacted.contains("<redacted>"), "\(arm.name): 가려진 자리가 없다 — \(redacted)")
    }

    /// 자리표시자 자신이 출력에 남지 않는다. 남으면 복원이 빠진 것이고, 상관 식별자가 깨진 채로
    /// 감사 로그에 실린다 — 가려진 것도 보존된 것도 아닌 제3의 상태다.
    @Test func placeholdersNeverSurviveIntoOutput() {
        let corpus = "request 550e8400-e29b-41d4-a716-446655440000 failed for "
            + "id=6ba7b810-9dad-11d1-80b4-00c04fd430c8"
        let redacted = ErrorRedaction.redact(corpus)
        #expect(!redacted.contains("~~UUID"))
        #expect(!redacted.contains("<uuid-"))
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
