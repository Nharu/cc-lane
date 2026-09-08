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
    /// **자리표시자의 문자류 선택이 이 패스의 계약이다.** `~`는 값 위치를 겨냥한 패턴 2a·2b의 값
    /// 문자류 `[A-Za-z0-9._~+/=-]` **안에** 있고, 고엔트로피 런 패턴 6·8의 문자류
    /// `[A-Za-z0-9+/_-]` **밖에** 있다. 이 비대칭이 두 방향을 동시에 준다 — UUID가 `Bearer`
    /// 뒤처럼 비밀이 오는 자리에 있으면 자리표시자째로 가려져 복원할 자리가 사라지고, 맨 산문에
    /// 있으면 어느 런 패턴에도 걸리지 않아 원문으로 복원된다. 자리표시자 본문도 5자 남짓이라
    /// 20자·32자 하한 어디에도 닿지 않는다.
    ///
    /// **"어떤 패턴에도 걸리지 않는 자리표시자"는 틀린 설계였다.** 그 형태(`<uuid-N>`)는
    /// catch-all 패턴만 검토하고 값 위치를 겨냥한 표적 패턴을 검토하지 않았다. `<`가 패턴 2a의 값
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
    /// **패턴 6은 원래 형태(숫자 AND 소문자, 20자 하한)를 유지하고 단일 클래스 고엔트로피 런은
    /// 패턴 8(32자 하한)이 덮는다.** 패턴 6을 2클래스로 넓히면 비밀은 더 잡히지만 camelCase 진단
    /// 어휘가 함께 가려진다 — 그 어휘들은 소문자+대문자 2클래스이고 20자를 넘는다. 원본 패턴이
    /// `숫자`를 요구한 것이 바로 그 어휘를 지키던 장치다. 반대로 단일 클래스 토큰(대문자 전용·
    /// 소문자 전용)은 어떤 2클래스 요구로도 잡히지 않으므로 **길이 하한으로만** 잡을 수 있고,
    /// 진단 어휘는 전부 27자 이하라 32자 하한에 걸리지 않는다.
    private static let patterns: [(expression: String, template: String)] = [
        // 1a·1b — PEM. 종결부가 없는 형상까지 닫아 **문자류 분포 의존을 제거한다**(관측된 누수를
        // 닫는 것이 아니라, 본문 라인에 숫자가 없으면 1단계를 축자 통과한다는 구조적 사실을 없앤다).
        ("(?s)-----BEGIN[^\n-]*-----.*?-----END[^\n-]*-----", "<redacted-pem>"),
        ("(?s)-----BEGIN[^\n-]*-----.*", "<redacted-pem-unterminated>"),
        // 2a — `Bearer` 뒤의 값. 8자 하한은 산문에 섞인 짧은 단어를 지키는 장치다.
        ("(?i)(bearer\\s+)[A-Za-z0-9._~+/=-]{8,}", "$1<redacted>"),
        // 2b — Authorization 헤더 **이름에 앵커한** 값. 스킴을 가리지 않으므로 `Basic`·`Digest`·
        //      사설 스킴을 함께 덮고, 하한이 4로 낮다.
        //
        // **하한을 낮춘 자리가 여기인 이유가 이 패턴의 전부다.** 닫아야 하는 형상은
        // `Authorization: Basic YWxhZGRpbg==`(12자)이고, 이것을 base64 꼬리 패턴의 16자 하한을
        // 낮춰 잡으면 하한이 문서 전역에 걸려 짧은 base64 조각이 전부 가려진다. 반대로 스킴 열거만
        // `bearer|basic` 으로 넓히면 8자 하한이 그대로라 값은 잡히지만 산문의 `Basic authentication`
        // 이 함께 가려진다 — 두 대안 다 실측으로 확인했다. 헤더 이름에 앵커하면 매치 자리가 헤더
        // 값으로 한정되고 그 안에는 산문이 올 수 없으므로, 낮은 하한이 거짓 양성을 만들 자리가
        // 구조적으로 없다. 4를 고른 근거는 `user:pass` 를 base64 로 실으면 4바이트 이상에서 항상
        // 8자 이상이 나오고, 그보다 짧은 것은 3바이트 이하(`a:b`)뿐이라 4가 그 퇴화 케이스까지
        // 덮는 가장 낮은 값이기 때문이다.
        //
        // 스킴 부분이 **선택이 아니라 필수**인 것도 계약이다. 선택으로 두면 2a 가 이미 가린
        // `Authorization: Bearer <redacted>` 에서 스킴 자리가 값으로 다시 매치돼 스킴까지 지워진다.
        ("(?i)((?:proxy-)?authorization\\s*[:=]\\s*[A-Za-z][A-Za-z0-9-]*\\s+)[A-Za-z0-9._~+/=-]{4,}",
         "$1<redacted>"),
        // 3 — URL 기본 인증의 비밀번호. 스킴·사용자·호스트는 남기고 비밀번호만 가린다 — 어느 서비스의
        //     어느 계정에서 난 실패인지가 감사 로그의 쓸모이고, 비밀은 비밀번호 자리에만 있다.
        //     `://` 를 요구하므로 `git@host:path` 나 메일 주소에는 닿지 않고, `@` 를 요구하므로
        //     포트만 붙은 URL 에도 닿지 않는다. **다만 포트 URL 이 이 파이프라인 전체를 무사히
        //     통과한다는 뜻은 아니다** — `https://example.com:8080/api/oauth/usage` 는 패턴 6의
        //     20자 하한에 정확히 걸려 이 패턴이 생기기 전부터 가려졌고, 그것은 여기서 고치지 않는다.
        ("(?i)\\b([a-z][a-z0-9+.-]*://)([^/?#\\s:@]+):([^/?#\\s@]+)@", "$1$2:<redacted>@"),
        // 4 — 키=값 형태. 정본은 단일 행이며 개행·들여쓰기를 실으면 리터럴 공백이 패턴에 섞인다.
        //
        // **키는 구분자로 이어붙인 복합까지 덮는다.** 어근 앞뒤로 `_`·`.`·`-` 로 이어진 마디를
        // 허용하므로 `secret_key`·`vault.token`·`x-api-key` 가 걸린다. camelCase 를 허용하지 않는
        // 것은 의도다 — `secretKey` 를 잡으려면 `tokenCount`·`refreshTokenExpiresAt` 같은 진단 키도
        // 함께 잡아야 하고, 둘은 구조가 같아 구별할 수단이 없다. 구분자를 요구하면 그 선이 그어진다.
        //
        // **값은 첫 공백에서 끊기지 않는다.** 옛 값부 `[^"',}\s]+` 는 `passphrase: correct horse
        // battery staple` 에서 첫 단어만 가리고 나머지 세 단어를 남겼다. 따옴표로 감싼 값과 감싸지
        // 않은 값을 나눠 덮되 **줄바꿈은 넘지 않는다** — 감싼 가지를 먼저 두어 JSON 객체에서 값
        // 하나만 소비하게 하고, 감싸지 않은 가지에서 `,`·`}` 를 제외해 같은 줄의 다음 필드까지
        // 삼키지 않게 한다. `\r` 을 함께 제외하는 것은 CRLF 출력에서 값이 줄 끝을 넘지 않게 하기
        // 위해서다.
        ("(?i)([\"']?(?:[A-Za-z0-9]+[_.-])*(?:password|passwd|passphrase|secret|token|access_token|refresh_token|id_token|client_secret|api[_-]?key|apikey)(?:[_.-][A-Za-z0-9]+)*[\"']?\\s*[:=]\\s*)(?:\"[^\"]*\"|'[^']*'|[^\"',}\\n\\r]+)", "$1<redacted>"),
        // 5 — base64 패딩 꼬리. **하한 16은 그대로 둔다** — 2b 가 헤더 값을 앵커로 덮으므로 이
        //     전역 하한을 낮출 이유가 사라졌고, 낮추면 `ver=v2 sha=abcd12==` 류가 함께 가려진다.
        ("[A-Za-z0-9+/]{16,}={1,2}", "<redacted>"),
        // 6 — 2클래스(숫자 AND 소문자) 고엔트로피 런, 20자 하한.
        ("(?=[A-Za-z0-9+/_-]*[0-9])(?=[A-Za-z0-9+/_-]*[a-z])[A-Za-z0-9+/_-]{20,}", "<redacted>"),
        // 7 — 16진 다이제스트.
        ("\\b[0-9a-fA-F]{32,}\\b", "<redacted>"),
        // 8 — 문자류 무관 길이 하한. 구 catch-all과 같은 32자 하한이라 커버리지 순감이 정의상 0이고,
        //     바뀐 것은 삭제가 아니라 문자류를 base64 계열까지 넓힌 것이다.
        ("[A-Za-z0-9+/_-]{32,}", "<redacted>"),
    ]
}
