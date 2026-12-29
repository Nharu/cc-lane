import CryptoKit
import Foundation

// 토큰 갱신기 전용 판독과 토큰 칸 치환. 로그인 판정 투영(`LoginCredentialProjection`)은 리프레시 토큰 값을
// 내지 않으므로, 갱신에 필요한 리프레시 토큰 원값과 원 자격 블롭은 이 파일의 형 하나만 연다. 원값을 읽는
// 접근자는 리프레시 토큰의 `revealedRefreshToken` 과 블롭의 `revealedBytes` 둘이고, 그 둘은 갱신기
// (`Collect/OAuthTokenRefresher.swift`) 밖에서 부르지 않는다. 담는 형은 모두 문자열 변환·반사·dump 로 값을
// 내지 않는다.
//
// 치환은 원 블롭의 다른 바이트를 그대로 두고 토큰 칸의 값 구간만 바꾼다. 디코더로 읽고 인코더로 다시 쓰면 키
// 순서·공백·이스케이프·다른 객체(`mcpOAuth` 등)의 바이트가 바뀌므로, 값 구간을 찾는 최소한의 JSON 스캐너를 이
// 파일 안에 둔다. 키가 없거나 겹치거나 모양이 어긋나면 치환하지 않는다.

/// 갱신 전용 판독의 세 모양. 판정 투영과 같은 기준으로 가른다.
enum LoginRefreshRead: Sendable {
    case credential(LoginRefreshCredential)
    /// CC 가 쓰는 죽은 표시 3중(두 토큰이 빈 문자열이고 만료가 0).
    case dead
    /// 알아보지 못한 모든 모양. idp 리프레시 토큰을 든 자격도 여기다.
    case unrecognized
}

/// 갱신에 필요한 값만 담은 판독 결과.
struct LoginRefreshCredential: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// 원 자격 블롭. 치환의 입력이다.
    let blob: LoginRefreshBlob
    let refresh: LoginRefreshSecret
    /// 저장된 액세스 토큰 만료(ms).
    let expiresAt: Int64
    /// 저장된 리프레시 토큰 만료 참고값(ms).
    let refreshTokenExpiresAt: Int64?

    var description: String { "LoginRefreshCredential(<redacted>)" }
    var debugDescription: String { "LoginRefreshCredential(<redacted>)" }
    var customMirror: Mirror { Mirror(self, children: [:]) }

    /// 블롭을 갱신 전용 형으로 읽는다.
    static func read(_ data: Data) -> LoginRefreshRead {
        let bytes = [UInt8](data)
        guard let fields = LoginRefreshScan.oauthFields(bytes), !fields.carriesIdentityProviderToken,
              let access = fields.string("accessToken"), let refresh = fields.string("refreshToken"),
              let expiresAt = fields.integer("expiresAt") else {
            return .unrecognized
        }
        if access.isEmpty, refresh.isEmpty, expiresAt == 0 { return .dead }
        guard !access.isEmpty, !refresh.isEmpty else { return .unrecognized }
        return .credential(LoginRefreshCredential(blob: LoginRefreshBlob(data), refresh: LoginRefreshSecret(refresh),
                                                  expiresAt: expiresAt,
                                                  refreshTokenExpiresAt: fields.integer("refreshTokenExpiresAt")))
    }

    /// 토큰 칸만 바꾼 새 블롭. `accessToken` 과 `expiresAt` 은 늘 바꾸고, `refreshToken` 은 새 값이 있을 때만
    /// 바꾼다. 새 값이 없으면 저장된 `refreshToken` 과 `refreshTokenExpiresAt` 은 바이트 그대로 남는다. 나머지
    /// 바이트도 그대로다. 블롭의 모양이 판독 때와 어긋나면 `nil`.
    static func replacingTokens(in blob: LoginRefreshBlob, accessToken: String, expiresAt: Int64,
                                refreshToken: String?) -> LoginRefreshBlob? {
        guard !accessToken.isEmpty, refreshToken.map({ !$0.isEmpty }) ?? true else { return nil }
        var bytes = [UInt8](blob.revealedBytes)
        guard let fields = LoginRefreshScan.oauthFields(bytes), !fields.carriesIdentityProviderToken,
              let accessRange = fields.ranges["accessToken"], fields.string("accessToken") != nil,
              let expiresRange = fields.ranges["expiresAt"], fields.integer("expiresAt") != nil else {
            return nil
        }
        var edits: [(range: Range<Int>, value: [UInt8])] = [
            (accessRange, LoginRefreshScan.encodeString(accessToken)),
            (expiresRange, Array(String(expiresAt).utf8)),
        ]
        if let refreshToken {
            guard let refreshRange = fields.ranges["refreshToken"], fields.string("refreshToken") != nil else {
                return nil
            }
            edits.append((refreshRange, LoginRefreshScan.encodeString(refreshToken)))
        }
        for edit in edits.sorted(by: { $0.range.lowerBound > $1.range.lowerBound }) {
            bytes.replaceSubrange(edit.range, with: edit.value)
        }
        return LoginRefreshBlob(Data(bytes))
    }

    /// 자격의 지문 — 두 토큰의 SHA-256 앞 16자리(소문자 16진수)다. 토큰이 같으면 블롭의 다른 칸이 바뀌어도 같다.
    /// 두 토큰을 읽지 못하면 블롭 전체로 계산한다. 원값을 되돌릴 수 없으므로 상태 파일에 실어도 된다.
    static func fingerprint(of blob: Data) -> String {
        var hasher = SHA256()
        if let fields = LoginRefreshScan.oauthFields([UInt8](blob)), let access = fields.string("accessToken"),
           let refresh = fields.string("refreshToken") {
            // 길이를 앞에 붙여 두 값의 경계를 가른다.
            for token in [access, refresh] {
                let bytes = Data(token.utf8)
                hasher.update(data: Data("\(bytes.count):".utf8))
                hasher.update(data: bytes)
            }
        } else {
            hasher.update(data: blob)
        }
        return String(hasher.finalize().map { String(format: "%02x", $0) }.joined().prefix(16))
    }

    /// 다른 슬롯으로 옮겨 간 자격에 토큰을 옮긴 결과.
    enum Transplant: Sendable {
        /// 지금 블롭에 새 토큰 칸만 옮겼다.
        case moved(LoginRefreshBlob)
        /// 지금 블롭의 리프레시 토큰이 요청에 쓴 것이 아니다.
        case differentToken
        /// 지금 블롭의 리프레시 토큰을 읽지 못했다.
        case unreadable
    }

    /// `pending` 의 토큰 칸(액세스 토큰·만료·리프레시 토큰)만 `current` 에 옮긴다. `current` 의 리프레시 토큰이
    /// 요청에 쓴 것(`used`)과 같을 때만 옮기고, `current` 의 나머지 바이트는 그대로다. 두 리프레시 토큰의 원값
    /// 비교는 여기 하나다.
    static func transplanting(_ pending: LoginRefreshBlob, into current: Data, used: LoginRefreshSecret) -> Transplant {
        let stored: LoginRefreshCredential
        switch read(current) {
        case .dead, .unrecognized:
            // 죽은 표시에는 견줄 리프레시 토큰이 없다. 다른 토큰이 나타난 것이 아니므로 버릴 근거가 못 된다.
            return .unreadable
        case .credential(let credential):
            stored = credential
        }
        guard stored.refresh.isSameToken(as: used) else { return .differentToken }
        guard let fields = LoginRefreshScan.oauthFields([UInt8](pending.revealedBytes)),
              let access = fields.string("accessToken"), let refresh = fields.string("refreshToken"),
              let expiresAt = fields.integer("expiresAt"),
              let moved = replacingTokens(in: stored.blob, accessToken: access, expiresAt: expiresAt,
                                          refreshToken: stored.refresh.isSameToken(as: LoginRefreshSecret(refresh))
                                              ? nil : refresh) else {
            return .unreadable
        }
        return .moved(moved)
    }
}

/// 리프레시 토큰 원값을 담는 값. 문자열 변환·반사·dump 어디로도 값이 나가지 않는다.
struct LoginRefreshSecret: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    private let raw: String

    init(_ raw: String) {
        self.raw = raw
    }

    var description: String { "LoginRefreshSecret(<redacted>)" }
    var debugDescription: String { "LoginRefreshSecret(<redacted>)" }
    var customMirror: Mirror { Mirror(self, children: [:]) }

    /// 원값. 갱신 요청 본문을 만드는 자리 하나에서만 읽는다.
    var revealedRefreshToken: String { raw }

    /// 두 토큰이 같은지만 돌려준다.
    func isSameToken(as other: LoginRefreshSecret) -> Bool {
        raw == other.raw
    }
}

/// 자격 블롭 원바이트를 담는 값. 문자열 변환·반사·dump 어디로도 바이트가 나가지 않는다.
struct LoginRefreshBlob: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    private let bytes: Data

    init(_ bytes: Data) {
        self.bytes = bytes
    }

    var description: String { "LoginRefreshBlob(<redacted>)" }
    var debugDescription: String { "LoginRefreshBlob(<redacted>)" }
    var customMirror: Mirror { Mirror(self, children: [:]) }

    /// 원바이트. 키체인 쓰기와 되읽기 비교 자리에서만 읽는다.
    var revealedBytes: Data { bytes }

    /// 메모리 안의 두 블롭이 바이트로 같은지만 돌려준다.
    func isSameBytes(as other: Data) -> Bool {
        bytes == other
    }
}

// MARK: - 최소 JSON 스캐너

/// `claudeAiOauth` 객체의 멤버 값 구간을 찾는 스캐너. 값 구간은 원 바이트의 반열린 구간이다.
enum LoginRefreshScan {
    /// 중첩 상한. 자격 블롭은 몇 단계를 넘지 않으므로 이보다 깊으면 모양이 어긋난 것이다.
    static let depthLimit = 32

    /// 읽은 멤버. 같은 키가 두 번 나온 키는 `duplicated` 에 들고 값 구간은 버린다.
    struct Fields {
        let bytes: [UInt8]
        var ranges: [String: Range<Int>] = [:]
        var duplicated: Set<String> = []
        var carriesIdentityProviderToken = false

        func string(_ key: String) -> String? {
            guard !duplicated.contains(key), let range = ranges[key] else { return nil }
            var cursor = LoginRefreshCursor(bytes: bytes, index: range.lowerBound)
            guard let value = cursor.string(), cursor.index == range.upperBound else { return nil }
            return value
        }

        func integer(_ key: String) -> Int64? {
            guard !duplicated.contains(key), let range = ranges[key], !range.isEmpty else { return nil }
            let digits = bytes[range]
            let unsigned = digits.first == UInt8(ascii: "-") ? digits.dropFirst() : digits[...]
            guard !unsigned.isEmpty, unsigned.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else { return nil }
            return Int64(String(decoding: digits, as: UTF8.self))
        }
    }

    /// 최상위 객체의 `claudeAiOauth` 객체를 읽는다. 최상위가 객체가 아니거나, 그 키가 없거나 두 번 나오거나,
    /// 값이 객체가 아니거나, 어디든 문법이 어긋나면 `nil`.
    static func oauthFields(_ bytes: [UInt8]) -> Fields? {
        var cursor = LoginRefreshCursor(bytes: bytes, index: 0)
        cursor.skipWhitespace()
        guard let top = cursor.objectMembers(depth: 0) else { return nil }
        cursor.skipWhitespace()
        guard cursor.index == bytes.count else { return nil }
        let oauth = top.filter { $0.key == "claudeAiOauth" }
        guard oauth.count == 1, let range = oauth.first?.value, bytes[range.lowerBound] == UInt8(ascii: "{") else {
            return nil
        }
        var inner = LoginRefreshCursor(bytes: bytes, index: range.lowerBound)
        guard let members = inner.objectMembers(depth: 1), inner.index == range.upperBound else { return nil }
        var fields = Fields(bytes: bytes)
        for member in members {
            if member.key == "idpRefreshToken" { fields.carriesIdentityProviderToken = true }
            if fields.ranges[member.key] != nil { fields.duplicated.insert(member.key) }
            fields.ranges[member.key] = member.value
        }
        return fields
    }

    /// JSON 문자열 리터럴. 따옴표·역슬래시·제어 문자만 이스케이프하고 나머지는 UTF-8 그대로다.
    static func encodeString(_ value: String) -> [UInt8] {
        var out: [UInt8] = [UInt8(ascii: "\"")]
        for byte in value.utf8 {
            if byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "\\") {
                out += [UInt8(ascii: "\\"), byte]
            } else if byte < 0x20 {
                out += Array(String(format: "\\u%04x", byte).utf8)
            } else {
                out.append(byte)
            }
        }
        out.append(UInt8(ascii: "\""))
        return out
    }
}

/// 바이트 위의 커서. 실패하면 `nil` 을 돌려주고, 위치는 실패한 자리에 남는다.
struct LoginRefreshCursor {
    let bytes: [UInt8]
    var index: Int

    mutating func skipWhitespace() {
        while index < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[index]) { index += 1 }
    }

    /// 여는 중괄호에서 시작해 닫는 중괄호 뒤로 간다. 멤버마다 키와 값 구간을 돌려준다.
    mutating func objectMembers(depth: Int) -> [(key: String, value: Range<Int>)]? {
        guard depth < LoginRefreshScan.depthLimit, index < bytes.count, bytes[index] == UInt8(ascii: "{") else {
            return nil
        }
        index += 1
        var members: [(key: String, value: Range<Int>)] = []
        skipWhitespace()
        if index < bytes.count, bytes[index] == UInt8(ascii: "}") {
            index += 1
            return members
        }
        while true {
            skipWhitespace()
            guard let key = string() else { return nil }
            skipWhitespace()
            guard index < bytes.count, bytes[index] == UInt8(ascii: ":") else { return nil }
            index += 1
            skipWhitespace()
            let start = index
            guard skipValue(depth: depth + 1) else { return nil }
            members.append((key, start..<index))
            skipWhitespace()
            guard index < bytes.count else { return nil }
            if bytes[index] == UInt8(ascii: ",") {
                index += 1
                continue
            }
            guard bytes[index] == UInt8(ascii: "}") else { return nil }
            index += 1
            return members
        }
    }

    /// 값 하나를 건너뛴다.
    mutating func skipValue(depth: Int) -> Bool {
        guard depth < LoginRefreshScan.depthLimit, index < bytes.count else { return false }
        let lead = bytes[index]
        if lead == UInt8(ascii: "{") { return objectMembers(depth: depth) != nil }
        if lead == UInt8(ascii: "[") { return skipArray(depth: depth) }
        if lead == UInt8(ascii: "\"") { return string() != nil }
        if lead == UInt8(ascii: "t") { return literal("true") }
        if lead == UInt8(ascii: "f") { return literal("false") }
        if lead == UInt8(ascii: "n") { return literal("null") }
        if lead == UInt8(ascii: "-") || (0x30...0x39).contains(lead) { return number() }
        return false
    }

    /// 한 글자 이스케이프가 풀어 쓰는 글자.
    private static let shortEscapes: [UInt8: Unicode.Scalar] = [
        UInt8(ascii: "\""): "\"", UInt8(ascii: "\\"): "\\", UInt8(ascii: "/"): "/", UInt8(ascii: "b"): "\u{08}",
        UInt8(ascii: "f"): "\u{0C}", UInt8(ascii: "n"): "\n", UInt8(ascii: "r"): "\r", UInt8(ascii: "t"): "\t",
    ]

    private mutating func skipArray(depth: Int) -> Bool {
        index += 1
        skipWhitespace()
        if index < bytes.count, bytes[index] == UInt8(ascii: "]") {
            index += 1
            return true
        }
        while true {
            skipWhitespace()
            guard skipValue(depth: depth + 1) else { return false }
            skipWhitespace()
            guard index < bytes.count else { return false }
            if bytes[index] == UInt8(ascii: ",") {
                index += 1
                continue
            }
            guard bytes[index] == UInt8(ascii: "]") else { return false }
            index += 1
            return true
        }
    }

    private mutating func literal(_ word: String) -> Bool {
        let expected = Array(word.utf8)
        guard index + expected.count <= bytes.count, Array(bytes[index..<(index + expected.count)]) == expected else {
            return false
        }
        index += expected.count
        return true
    }

    private mutating func number() -> Bool {
        let start = index
        if bytes[index] == UInt8(ascii: "-") { index += 1 }
        let digitsStart = index
        while index < bytes.count, (0x30...0x39).contains(bytes[index]) { index += 1 }
        guard index > digitsStart else { return false }
        if index < bytes.count, bytes[index] == UInt8(ascii: ".") {
            index += 1
            let fraction = index
            while index < bytes.count, (0x30...0x39).contains(bytes[index]) { index += 1 }
            guard index > fraction else { return false }
        }
        if index < bytes.count, bytes[index] == UInt8(ascii: "e") || bytes[index] == UInt8(ascii: "E") {
            index += 1
            if index < bytes.count, bytes[index] == UInt8(ascii: "+") || bytes[index] == UInt8(ascii: "-") {
                index += 1
            }
            let exponent = index
            while index < bytes.count, (0x30...0x39).contains(bytes[index]) { index += 1 }
            guard index > exponent else { return false }
        }
        return index > start
    }

    /// 따옴표에서 시작하는 문자열 리터럴을 읽어 풀어 쓴 값을 돌려준다.
    mutating func string() -> String? {
        guard index < bytes.count, bytes[index] == UInt8(ascii: "\"") else { return nil }
        index += 1
        var scalars = String.UnicodeScalarView()
        var raw: [UInt8] = []
        func flush() -> Bool {
            guard !raw.isEmpty else { return true }
            guard let text = String(bytes: raw, encoding: .utf8) else { return false }
            scalars.append(contentsOf: text.unicodeScalars)
            raw.removeAll()
            return true
        }
        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            if byte == UInt8(ascii: "\"") {
                guard flush() else { return nil }
                return String(scalars)
            }
            guard byte >= 0x20 else { return nil }
            guard byte == UInt8(ascii: "\\") else {
                raw.append(byte)
                continue
            }
            guard flush(), index < bytes.count else { return nil }
            let escape = bytes[index]
            index += 1
            if let short = Self.shortEscapes[escape] {
                scalars.append(short)
            } else if escape == UInt8(ascii: "u"), let scalar = unicodeEscape() {
                scalars.append(scalar)
            } else {
                return nil
            }
        }
        return nil
    }

    /// `\u` 뒤의 네 자리. 상위 대리 문자는 바로 뒤의 하위 대리 문자와 짝을 지어야 한다.
    private mutating func unicodeEscape() -> Unicode.Scalar? {
        guard let high = hexQuad() else { return nil }
        if (0xD800...0xDBFF).contains(high) {
            guard index + 1 < bytes.count, bytes[index] == UInt8(ascii: "\\"), bytes[index + 1] == UInt8(ascii: "u")
            else { return nil }
            index += 2
            guard let low = hexQuad(), (0xDC00...0xDFFF).contains(low) else { return nil }
            return Unicode.Scalar(0x10000 + ((high - 0xD800) << 10) + (low - 0xDC00))
        }
        guard !(0xDC00...0xDFFF).contains(high) else { return nil }
        return Unicode.Scalar(high)
    }

    private mutating func hexQuad() -> UInt32? {
        guard index + 4 <= bytes.count else { return nil }
        var value: UInt32 = 0
        for byte in bytes[index..<(index + 4)] {
            let nibble: UInt32
            if (0x30...0x39).contains(byte) {
                nibble = UInt32(byte - 0x30)
            } else if (0x41...0x46).contains(byte) {
                nibble = UInt32(byte - 0x41 + 10)
            } else if (0x61...0x66).contains(byte) {
                nibble = UInt32(byte - 0x61 + 10)
            } else {
                return nil
            }
            value = value << 4 | nibble
        }
        index += 4
        return value
    }
}
