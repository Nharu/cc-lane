import Foundation

/// 감사 로그·CLI에 실리기 전에 에러 서술에서 알려진 비밀 형태를 가린다.
///
/// mechanism 에러에는 자격증명이 섞여 들어올 수 있다(토큰을 담은 서브프로세스 출력이 그대로
/// 감싸이는 경우). 이 문자열은 append-only 감사 jsonl에 영속되고 CLI stderr로 나가므로, 한 번
/// 새면 회수할 수 없다.
///
/// **코디네이터의 비공개 헬퍼가 아니라 독립 타입인 것이 요건이다.** 이 레포는 `@testable import`가
/// 0건이므로 코디네이터 안에 숨어 있으면 테스트가 구조적으로 불가능하고, 정규식을 테스트 쪽에
/// 재전사하면 재는 대상이 실제 코드가 아니라 사본이 된다.
package enum ErrorRedaction {
    /// 감사·CLI에 실을 수 있는 형태로 에러를 서술한다.
    package static func describe(_ error: any Error) -> String {
        redact(String(describing: error))
    }

    /// 임의 문자열에서 비밀 형태를 가리고 길이를 제한한다.
    ///
    /// 순서가 계약이다 — ① UUID를 자리표시자로 보호하고 ② 패턴을 적용하고 ③ 원문을 복원한 뒤
    /// ④ 절단한다. 복원을 절단보다 뒤로 미루면 자리표시자가 잘린 채 남아 상관 식별자가 깨지고,
    /// UUID 보호가 없으면 catch-all 길이 패턴이 상관 식별자를 통째로 삼켜 포렌식이 불가능해진다.
    package static func redact(_ text: String) -> String {
        var (working, restorations) = protectingUUIDs(in: text)
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern.expression) else { continue }
            working = regex.stringByReplacingMatches(
                in: working,
                range: NSRange(working.startIndex..., in: working),
                withTemplate: pattern.template)
        }
        for (placeholder, original) in restorations {
            working = working.replacingOccurrences(of: placeholder, with: original)
        }
        if working.count > maxLength {
            working = String(working.prefix(maxLength)) + "…(truncated)"
        }
        return working
    }

    package static let maxLength = 512

    /// UUID를 자리표시자로 치환해 길이 하한 패턴이 상관 식별자를 삼키는 것을 막는다.
    /// UUID 자신은 36자 `[A-Za-z0-9-]` 런이라 보호가 없으면 catch-all에 그대로 먹힌다.
    ///
    /// **자리표시자의 문자류 선택이 이 패스의 계약이다.** `~`는 값 위치를 겨냥한 패턴 2의 값
    /// 문자류 `[A-Za-z0-9._~+/=-]` **안에** 있고, 고엔트로피 런 패턴 5·7의 문자류
    /// `[A-Za-z0-9+/_-]` **밖에** 있다. 이 비대칭이 두 방향을 동시에 준다 — UUID가 `Bearer`
    /// 뒤처럼 비밀이 오는 자리에 있으면 자리표시자째로 가려져 복원할 자리가 사라지고, 맨 산문에
    /// 있으면 어느 런 패턴에도 걸리지 않아 원문으로 복원된다. 자리표시자 본문도 5자 남짓이라
    /// 20자·32자 하한 어디에도 닿지 않는다.
    ///
    /// **"어떤 패턴에도 걸리지 않는 자리표시자"는 틀린 설계였다.** 그 형태(`<uuid-N>`)는
    /// catch-all 패턴만 검토하고 값 위치를 겨냥한 표적 패턴을 검토하지 않았다. `<`가 패턴 2의 값
    /// 문자류에 없어 `Authorization: Bearer <UUID>`의 매치가 구조적으로 실패했고, 이어지는 무조건
    /// 복원이 원문을 되돌려 놓아 **보호 패스가 레드액션을 무력화했다** — 가려지던 자리가 새는
    /// 커버리지 순감이다.
    private static func protectingUUIDs(in text: String) -> (String, [(String, String)]) {
        guard let regex = try? NSRegularExpression(pattern: uuidExpression) else { return (text, []) }
        let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        guard !matches.isEmpty else { return (text, []) }

        var working = text
        var restorations: [(String, String)] = []
        // 뒤에서 앞으로 치환해 앞선 치환이 뒤 매치의 범위를 밀지 않게 한다.
        for (offset, match) in matches.enumerated().reversed() {
            guard let range = Range(match.range, in: working) else { continue }
            let original = String(working[range])
            let placeholder = "~~UUID\(offset)~~"
            working.replaceSubrange(range, with: placeholder)
            restorations.append((placeholder, original))
        }
        return (working, restorations)
    }

    private static let uuidExpression =
        "\\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\\b"

    /// 적용 순서가 곧 우선순위다. PEM은 본문이 다른 패턴에 조각조각 먹히기 전에 통째로 가려야 한다.
    ///
    /// **패턴 5는 원래 형태(숫자 AND 소문자, 20자 하한)를 유지하고 단일 클래스 고엔트로피 런은
    /// 패턴 7(32자 하한)이 덮는다.** 패턴 5를 2클래스로 넓히면 비밀은 더 잡히지만 camelCase 진단
    /// 어휘가 함께 가려진다 — 그 어휘들은 소문자+대문자 2클래스이고 20자를 넘는다. 원본 패턴 5가
    /// `숫자`를 요구한 것이 바로 그 어휘를 지키던 장치다. 반대로 단일 클래스 토큰(대문자 전용·
    /// 소문자 전용)은 어떤 2클래스 요구로도 잡히지 않으므로 **길이 하한으로만** 잡을 수 있고,
    /// 진단 어휘는 전부 27자 이하라 32자 하한에 걸리지 않는다.
    private static let patterns: [(expression: String, template: String)] = [
        // 1a·1b — PEM. 종결부가 없는 형상까지 닫아 **문자류 분포 의존을 제거한다**(관측된 누수를
        // 닫는 것이 아니라, 본문 라인에 숫자가 없으면 1단계를 축자 통과한다는 구조적 사실을 없앤다).
        ("(?s)-----BEGIN[^\n-]*-----.*?-----END[^\n-]*-----", "<redacted-pem>"),
        ("(?s)-----BEGIN[^\n-]*-----.*", "<redacted-pem-unterminated>"),
        // 2 — Authorization 헤더류.
        ("(?i)(bearer\\s+)[A-Za-z0-9._~+/=-]{8,}", "$1<redacted>"),
        // 3 — 키=값 형태. 정본은 단일 행이며 개행·들여쓰기를 실으면 리터럴 공백이 패턴에 섞인다.
        ("(?i)([\"']?(?:password|passwd|passphrase|secret|token|access_token|refresh_token|id_token|client_secret|api[_-]?key|apikey)[\"']?\\s*[:=]\\s*)[\"']?[^\"',}\\s]+[\"']?", "$1<redacted>"),
        // 4 — base64 패딩 꼬리.
        ("[A-Za-z0-9+/]{16,}={1,2}", "<redacted>"),
        // 5 — 2클래스(숫자 AND 소문자) 고엔트로피 런, 20자 하한.
        ("(?=[A-Za-z0-9+/_-]*[0-9])(?=[A-Za-z0-9+/_-]*[a-z])[A-Za-z0-9+/_-]{20,}", "<redacted>"),
        // 6 — 16진 다이제스트.
        ("\\b[0-9a-fA-F]{32,}\\b", "<redacted>"),
        // 7 — 문자류 무관 길이 하한. 구 catch-all과 같은 32자 하한이라 커버리지 순감이 정의상 0이고,
        //     바뀐 것은 삭제가 아니라 문자류를 base64 계열까지 넓힌 것이다.
        ("[A-Za-z0-9+/_-]{32,}", "<redacted>"),
    ]
}
