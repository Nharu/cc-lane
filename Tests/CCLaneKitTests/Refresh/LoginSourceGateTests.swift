import Foundation
import Testing
@testable import CCLaneKit

// 로그인 판정기의 소스 게이트. 판정기 소스가 쓰기·리프레시·자식 프로세스·출력·홈 디렉터리 해석에
// 닿는 이름을 담지 않고, 위험한 이름은 정해진 한 파일에만 있으며, 판정기 시험은 네트워크·실제
// keychain·계정 디렉터리에 닿는 호출 모양을 담지 않는다는 것을 파일 전체에 대해 단언한다.
//
// 금지 리터럴은 모두 연결로 만든다. 이 파일은 소스를 열거하려고 파일 API 를 쓰므로 시험 쪽 금지에서
// 자신을 통째로 뺀다. 모든 금지 목록에는 그 목록이 실제로 발화함을 보이는 쌍둥이 시험이 있다 —
// 오늘 위반이 0건인 게이트는 「검사가 아무것도 보지 않는다」여도 같은 초록을 낸다.
//
// 일치 방식은 이름마다 정한다. 부분 문자열로 맞추면 `group.addTask {` 가 `Task {` 에,
// `DispatchSourceTimer` 가 `Timer` 에, `claudeAiOauth` 가 따옴표 붙은 이름에, `httpBodyStream` 이
// `httpBody` 에, `ProcessInfo` 가 `Process` 에 걸린다.

@Suite struct LoginSourceGateTests {

    // MARK: - 일치 방식

    enum Match {
        /// 줄 안 어디든.
        case substring(String)
        /// 앞뒤가 모두 식별자 경계.
        case token(String)
        /// 앞만 식별자 경계, 뒤는 열어 둔다.
        case leading(String)
        /// 정규식.
        case pattern(String)

        func hits(_ line: String) -> Bool {
            switch self {
            case .substring(let literal):
                return line.contains(literal)
            case .token(let literal):
                return LoginSourceGateTests.containsToken(line, literal)
            case .leading(let literal):
                return !LoginSourceGateTests.leadingRanges(line, literal).isEmpty
            case .pattern(let expression):
                return !LoginSourceGateTests.patternRanges(line, expression).isEmpty
            }
        }

        var literal: String {
            switch self {
            case .substring(let text), .token(let text), .leading(let text), .pattern(let text):
                return text
            }
        }
    }

    struct Rule {
        let match: Match
        /// 이 이름을 가져도 되는 파일 이름.
        var exempt: Set<String> = []
    }

    struct SourceFile {
        let name: String
        let text: String
    }

    // MARK: - 식별자 경계 매처

    /// `line` 안에서 `token` 이 식별자 전체로 나타나는 범위 전부.
    static func tokenRanges(_ line: String, _ token: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        var searchStart = line.startIndex
        while let found = line.range(of: token, range: searchStart..<line.endIndex) {
            let openedCleanly = found.lowerBound == line.startIndex
                || !isIdentifierCharacter(line[line.index(before: found.lowerBound)])
            let closedCleanly = found.upperBound == line.endIndex
                || !isIdentifierCharacter(line[found.upperBound])
            if openedCleanly && closedCleanly { ranges.append(found) }
            searchStart = line.index(after: found.lowerBound)
        }
        return ranges
    }

    static func containsToken(_ line: String, _ token: String) -> Bool {
        !tokenRanges(line, token).isEmpty
    }

    /// 앞만 식별자 경계인 출현. 접두사 금지에 쓴다.
    static func leadingRanges(_ line: String, _ prefix: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        var searchStart = line.startIndex
        while let found = line.range(of: prefix, range: searchStart..<line.endIndex) {
            if found.lowerBound == line.startIndex
                || !isIdentifierCharacter(line[line.index(before: found.lowerBound)]) {
                ranges.append(found)
            }
            searchStart = line.index(after: found.lowerBound)
        }
        return ranges
    }

    static func patternRanges(_ text: String, _ expression: String) -> [Range<String.Index>] {
        guard let regex = try? NSRegularExpression(pattern: expression, options: [.anchorsMatchLines]) else {
            Issue.record("정규식이 잘못됐다: \(expression)")
            return []
        }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
            .compactMap { Range($0.range, in: text) }
    }

    private static func isIdentifierCharacter(_ character: Character) -> Bool {
        character.isASCII && (character.isLetter || character.isNumber || character == "_")
    }

    static func numberedLines(_ text: String) -> [(Int, String)] {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .enumerated()
            .map { ($0.offset + 1, String($0.element)) }
    }

    /// 파일마다 규칙을 줄 단위로 적용한 위반 목록.
    static func offenses(_ file: SourceFile, _ rules: [Rule]) -> [String] {
        var found: [String] = []
        for (number, line) in numberedLines(file.text) {
            for rule in rules where !rule.exempt.contains(file.name) && rule.match.hits(line) {
                found.append("\(file.name):\(number) [\(rule.match.literal)]")
            }
        }
        return found
    }

    // MARK: - 금지 목록

    private static let remoteExempt: Set<String> = [
        "LoginRemoteProbe.swift", "LoginPlaintextStorePresence.swift", "LoginCredentialAccessCheck.swift",
    ]

    /// 우회 철자 `case _:`·`case _ where`.
    static let wildcardCase = "(^|[^A-Za-z0-9_])" + "case" + "[ \\t]+(let[ \\t]+)?_[ \\t]*(:|where[^A-Za-z0-9_])"

    /// 식별자 경계의 `stat(`.
    static let statCall = "(^|[^A-Za-z0-9_])" + "st" + "at\\("

    /// 빌드 전 가드의 홈 디렉터리 이름들.
    static let homeDirectoryNames = [
        "NSHome" + "Directory", "homeDirectory" + "ForCurrentUser", "expandingTilde" + "InPath",
        "NSSearchPath" + "ForDirectoriesInDomains", "getpw" + "uid", "getpw" + "nam",
    ]

    static let homeDirectoryPatterns = [
        "URL\\.(home|applicationSupport|library|documents|desktop|downloads|user)" + "Directory",
        "\\.urls?\\(for:[ \\t]*\\.(home|applicationSupport|library|documents|desktop|downloads|user)" + "Directory",
    ]

    private static func homeDirectoryRules() -> [Rule] {
        homeDirectoryNames.map { Rule(match: .substring($0)) }
            + homeDirectoryPatterns.map { Rule(match: .pattern($0)) }
    }

    /// 판정기 소스(`Sources/CCLaneKit/Refresh/`) 금지.
    static let productionRules: [Rule] = {
        var rules: [Rule] = []
        // 엔드포인트
        for literal in ["oauth" + "/token", "/rev" + "oke", "token_type" + "_hint", "grant" + "_type",
                        "refresh" + "_token", "/api/oauth" + "/validate", "/api/oauth" + "/usage", "/v1" + "/oauth"] {
            rules.append(Rule(match: .substring(literal)))
        }
        // HTTP 모양
        for method in ["PO" + "ST", "PU" + "T", "DEL" + "ETE", "PAT" + "CH"] {
            rules.append(Rule(match: .substring("\"" + method + "\"")))
        }
        rules.append(Rule(match: .token("http" + "Body"), exempt: ["LoginHTTPSProbe.swift"]))
        rules.append(Rule(match: .token("http" + "BodyStream"), exempt: ["LoginHTTPSProbe.swift"]))
        // keychain 변경과 네이티브 호출
        for literal in ["add-generic" + "-password", "delete-generic" + "-password", ".wri" + "te(",
                        "kSecReturn" + "Data"] {
            rules.append(Rule(match: .substring(literal)))
        }
        for prefix in ["Sec" + "Item", "Sec" + "Keychain", "Sec" + "Access", "Sec" + "ACL",
                       "Sec" + "TrustedApplication"] {
            rules.append(Rule(match: .leading(prefix)))
        }
        // 프로세스
        rules.append(Rule(match: .token("Pro" + "cess")))
        for literal in ["NS" + "Task", "posix" + "_spawn", "executable" + "Path", "/usr/bin" + "/env",
                        "\"cla" + "ude\"", "/cla" + "ude", "bin/cla" + "ude"] {
            rules.append(Rule(match: .substring(literal)))
        }
        rules.append(Rule(match: .token("Security" + "Spawn"), exempt: ["LoginJudges.swift"]))
        rules.append(Rule(match: .token("Security" + "Spawner")))
        rules.append(Rule(match: .token("SecurityCLI" + "Keychain"), exempt: ["LoginJudges.swift"]))
        // 변경 기계
        for literal in ["Mutation" + "Intent", "Mutation" + "Coordinator", "Lane" + "Lock", ".ref" + "resh("] {
            rules.append(Rule(match: .substring(literal)))
        }
        // 출력
        for literal in ["usage" + ".json", "Log" + "ger(", "os" + "_log", "NS" + "Log", "privacy: " + ".public",
                        "Error" + "Redaction", "Audit" + "Log"] {
            rules.append(Rule(match: .substring(literal)))
        }
        rules.append(Rule(match: .leading("pri" + "nt(")))
        // 백그라운드 작업
        rules.append(Rule(match: .leading("Ta" + "sk {")))
        rules.append(Rule(match: .substring("File" + "Manager")))
        // 포괄 갈래
        rules.append(Rule(match: .substring("defa" + "ult:"), exempt: remoteExempt))
        rules.append(Rule(match: .pattern(wildcardCase)))
        // 환경과 홈 디렉터리
        rules += homeDirectoryRules()
        rules.append(Rule(match: .substring("kSecUseDataProtection" + "Keychain")))
        rules.append(Rule(match: .pattern("(^|[^A-Za-z0-9_])" + "backups" + "/")))
        rules.append(Rule(match: .token("get" + "env")))
        rules.append(Rule(match: .token("Process" + "Info")))
        return rules
    }()

    /// 판정기 시험(`Tests/CCLaneKitTests/Refresh/`, 이 파일 제외) 금지.
    static let testRules: [Rule] = {
        var rules: [Rule] = []
        for literal in ["URLSession" + "(", "URLSession" + ".shared", ".init(" + "configuration", ".data" + "Task(",
                        ".data(" + "for", ".bytes(" + "for", "URL" + "Protocol", "NW" + "Connection",
                        "Data(" + "contentsOf", "String(" + "contentsOf"] {
            rules.append(Rule(match: .substring(literal)))
        }
        for name in ["Login" + "Judges", "Security" + "Spawn", "Security" + "Spawner", "SecurityCLI" + "Keychain",
                     "LegacyKeychain" + "API", "Attribute" + "Query", "Pro" + "cess"] {
            rules.append(Rule(match: .token(name)))
        }
        for prefix in ["Sec" + "Item", "Sec" + "Keychain"] {
            rules.append(Rule(match: .leading(prefix)))
        }
        for literal in ["/usr/bin" + "/security", "login" + ".keychain", "/.cla" + "ude", ".cla" + "ude-",
                        ".cla" + "ude.json", "File" + "Manager"] {
            rules.append(Rule(match: .substring(literal)))
        }
        rules += homeDirectoryRules()
        return rules
    }()

    /// 프로덕션 구현 타입은 정적 멤버 접근으로만 닿는다.
    static let staticOnlyEntrances: [(type: String, members: [String])] = [
        ("LoginHTTPS" + "Probe", [".makeConfiguration", ".makeRequest", ".preflightAccepts", ".redirectDecision",
                                  ".challengeDisposition"]),
        ("LoginFileStat" + "Presence", [".classify"]),
        ("LoginKeychain" + "AccessCheck", [".classify"]),
    ]

    static func staticOnlyOffenses(_ file: SourceFile) -> [String] {
        var found: [String] = []
        for (number, line) in numberedLines(file.text) {
            for entrance in staticOnlyEntrances {
                for range in tokenRanges(line, entrance.type) {
                    let rest = line[range.upperBound...]
                    let allowed = entrance.members.contains { member in
                        rest.hasPrefix(member) && !(rest.dropFirst(member.count).first.map(isIdentifierCharacter) ?? false)
                    }
                    if !allowed { found.append("\(file.name):\(number) [\(entrance.type)]") }
                }
            }
        }
        return found
    }

    // MARK: - 단독 소유

    struct Ownership {
        let match: Match
        /// 이 이름을 가져도 되는 파일 이름.
        let owners: Set<String>
        /// 소유 파일마다 실제로 있어야 하는가. 암묵 원시값처럼 문면에 없는 소유는 false.
        let mustAppear: Bool

        init(match: Match, owners: Set<String>, mustAppear: Bool = true) {
            self.match = match
            self.owners = owners
            self.mustAppear = mustAppear
        }

        init(match: Match, owner: String, mustAppear: Bool = true) {
            self.init(match: match, owners: [owner], mustAppear: mustAppear)
        }
    }

    static let ownerships: [Ownership] = [
        Ownership(match: .substring("\"logged" + "_out\""), owner: "LoginJudgment.swift"),
        Ownership(match: .substring("\"o" + "k\""), owner: "LoginJudgment.swift", mustAppear: false),
        Ownership(match: .substring("\"rev" + "oked\""), owner: "LoginJudgment.swift", mustAppear: false),
        Ownership(match: .substring("\"misconfig" + "ured\""), owner: "LoginJudgment.swift", mustAppear: false),
        Ownership(match: .substring("LoginCarry" + "("), owner: "LoginCarry.swift"),
        Ownership(match: .substring("LoginReadSuspension" + "("), owner: "LoginCarry.swift"),
        Ownership(match: .substring(".remoteSystemic" + "401"), owner: "LoginJudge.swift"),
        // 자격 지문은 토큰 원값이 판독 파일 밖으로 나가지 않게 그 파일 안에서 해시한다.
        Ownership(match: .substring("Crypto" + "Kit"), owners: ["LoginSlotNaming.swift", "LoginRefreshCredential.swift"]),
        Ownership(match: .substring("JSON" + "Decoder"), owner: "LoginCredentialProjection.swift"),
        Ownership(match: .token("Keychain" + "Store"), owner: "LoginCredentialReading.swift"),
        Ownership(match: .substring("AttributeQuery" + ".copyMatching"), owner: "LoginCredentialAccessCheck.swift"),
        Ownership(match: .substring("LegacyKeychainAPI" + ".open"), owner: "LoginCredentialAccessCheck.swift"),
        Ownership(match: .substring("LegacyKeychainAPI" + ".decryptAccess"), owner: "LoginCredentialAccessCheck.swift"),
        Ownership(match: .substring("Task" + ".detached"), owner: "LoginKeychainRelay.swift"),
        Ownership(match: .substring("Dispatch" + "Source"), owner: "LoginKeychainRelay.swift"),
        Ownership(match: .token("Ti" + "mer"), owner: "LoginKeychainRelay.swift", mustAppear: false),
        Ownership(match: .substring("OSAllocated" + "UnfairLock"), owner: "LoginKeychainRelay.swift"),
        Ownership(match: .pattern(statCall), owner: "LoginPlaintextStorePresence.swift"),
        Ownership(match: .token("err" + "no"), owner: "LoginPlaintextStorePresence.swift"),
        Ownership(match: .substring("URL" + "Session"), owner: "LoginHTTPSProbe.swift"),
        Ownership(match: .token("SecurityCLI" + "Keychain"), owner: "LoginJudges.swift"),
        Ownership(match: .token("Security" + "Spawn"), owner: "LoginJudges.swift"),
        Ownership(match: .substring("LegacyKeychainAPI" + ".defaultKeychainPath"), owner: "LoginJudges.swift"),
    ]

    static func ownershipOffenses(_ files: [SourceFile]) -> [String] {
        var found: [String] = []
        for ownership in ownerships {
            let owners = ownership.owners.sorted().joined(separator: ", ")
            for file in files where !ownership.owners.contains(file.name) {
                for (number, line) in numberedLines(file.text) where ownership.match.hits(line) {
                    found.append("\(file.name):\(number) [\(ownership.match.literal) 는 \(owners) 소유]")
                }
            }
        }
        return found
    }

    /// 리프레시 토큰과 자격 블롭 원문을 꺼내는 두 접근자. 판독 파일과 토큰 갱신기에만 있다.
    static let revealedAccessors = ["revealed" + "RefreshToken", "revealed" + "Bytes"]
    static let revealedOwners: Set<String> = ["LoginRefreshCredential.swift", "OAuthTokenRefresher.swift"]

    static func revealedOffenses(_ files: [SourceFile]) -> [String] {
        var found: [String] = []
        for file in files where !revealedOwners.contains(file.name) {
            for (number, line) in numberedLines(file.text) {
                for name in revealedAccessors where containsToken(line, name) {
                    found.append("\(file.name):\(number) [\(name)]")
                }
            }
        }
        return found
    }

    /// 본문 여는 중괄호부터 짝이 맞는 닫는 중괄호까지의 범위. `after` 뒤의 첫 `{` 에서 센다.
    static func braceBody(in text: String, after start: String.Index) -> Range<String.Index>? {
        guard let open = text[start...].firstIndex(of: "{") else { return nil }
        var depth = 0
        var cursor = open
        while cursor < text.endIndex {
            if text[cursor] == "{" { depth += 1 }
            if text[cursor] == "}" {
                depth -= 1
                if depth == 0 { return open..<text.index(after: cursor) }
            }
            cursor = text.index(after: cursor)
        }
        return nil
    }

    static func declarationBody(_ declaration: String, in text: String) -> Range<String.Index>? {
        guard let found = text.range(of: declaration) else { return nil }
        return braceBody(in: text, after: found.upperBound)
    }

    /// 요청 본문 검사의 두 형태는 정해진 파일의 송신 전 점검 본문 안에 한 번씩만 있다.
    static func requestBodyOffenses(_ file: SourceFile) -> [String] {
        let preflight = declarationBody("static func preflight" + "Accepts(", in: file.text)
        guard let preflight else { return ["\(file.name) [송신 전 점검 선언이 없다]"] }
        var found: [String] = []
        for name in ["http" + "Body", "http" + "BodyStream"] {
            let form = name + " == " + "nil"
            let occurrences = tokenRanges(file.text, name)
            let exact = occurrences.filter { file.text[$0.lowerBound...].hasPrefix(form) }
            if occurrences.count != 1 || exact.count != 1 {
                found.append("\(file.name) [\(name) 출현 \(occurrences.count), 정확한 형태 \(exact.count)]")
            }
            for range in occurrences where !preflight.contains(range.lowerBound) {
                found.append("\(file.name) [\(name) 가 송신 전 점검 밖에 있다]")
            }
        }
        return found
    }

    // MARK: - keychain 네이티브 파일의 판정기 멤버

    static let legacyMembers = ["static func decrypt" + "Access(", "static func defaultKeychain" + "Path("]

    static let legacySecretReads = [
        "SecKeychain" + "FindGenericPassword", "SecKeychain" + "ItemCopyContent",
        "SecKeychain" + "ItemCopyAttributesAndData", "kSecReturn" + "Data",
    ]

    static func legacyOffenses(_ text: String) -> [String] {
        var found: [String] = []
        for member in legacyMembers {
            let count = text.components(separatedBy: member).count - 1
            if count != 1 {
                found.append("[\(member) 선언 \(count)건]")
                continue
            }
            guard let body = declarationBody(member, in: text) else {
                found.append("[\(member) 본문을 찾지 못했다]")
                continue
            }
            var closures: [Range<String.Index>] = []
            var cursor = body.lowerBound
            let guardName = "withUserInteraction" + "Disabled"
            while let use = text.range(of: guardName, range: cursor..<body.upperBound) {
                if let closure = braceBody(in: text, after: use.upperBound), closure.upperBound <= body.upperBound {
                    closures.append(closure)
                }
                cursor = use.upperBound
            }
            let bodyText = String(text[body])
            let offset = text.distance(from: text.startIndex, to: body.lowerBound)
            for call in patternRanges(bodyText, "(^|[^A-Za-z0-9_])" + "Sec[A-Za-z0-9_]*\\(") {
                let name = bodyText[call].drop { !$0.isUppercase }.dropLast()
                if name.hasSuffix("GetType" + "ID") { continue }
                let position = text.index(text.startIndex,
                                          offsetBy: offset + bodyText.distance(from: bodyText.startIndex, to: call.lowerBound))
                if !closures.contains(where: { $0.contains(position) }) {
                    found.append("[\(member) 의 \(name) 가 상호작용 차단 밖에 있다]")
                }
            }
        }
        for name in legacySecretReads where text.contains(name) {
            found.append("[\(name)]")
        }
        return found
    }

    // MARK: - 소스 읽기

    private static let root = packageRootDirectory()

    private static func files(under relative: String, excluding excluded: Set<String> = []) throws -> [SourceFile] {
        let directory = root.appendingPathComponent(relative, isDirectory: true)
        guard let walker = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil) else {
            return []
        }
        var found: [SourceFile] = []
        for case let url as URL in walker where url.pathExtension == "swift" {
            let name = url.lastPathComponent
            if excluded.contains(name) { continue }
            found.append(SourceFile(name: name, text: try String(contentsOf: url, encoding: .utf8)))
        }
        return found.sorted { $0.name < $1.name }
    }

    private static let gateFileName = "LoginSourceGateTests.swift"
    private static let productionDirectory = "Sources/CCLaneKit/Refresh"
    private static let testDirectory = "Tests/CCLaneKitTests/Refresh"
    private static let legacyFile = "Sources/CCLaneKit/Keychain/LegacyKeychainAPI.swift"

    // MARK: - 트리에 대한 단언

    @Test func productionSourcesCarryNoForbiddenName() throws {
        let sources = try Self.files(under: Self.productionDirectory)
        #expect(sources.count >= 13, "판정기 소스를 다 찾지 못했다 — 스캔 배선이 끊겼다: \(sources.count)")
        #expect(sources.contains { $0.name == "LoginRefreshCredential.swift" })
        let found = sources.flatMap { Self.offenses($0, Self.productionRules) }
        #expect(found.isEmpty, "판정기 소스가 금지된 이름을 담고 있다: \(found.joined(separator: ", "))")
    }

    @Test func ownedNamesStayInTheirOwnerFile() throws {
        let sources = try Self.files(under: Self.productionDirectory)
        let found = Self.ownershipOffenses(sources)
        #expect(found.isEmpty, "소유 파일 밖에 소유 이름이 있다: \(found.joined(separator: ", "))")

        let byName = Dictionary(uniqueKeysWithValues: sources.map { ($0.name, $0) })
        for ownership in Self.ownerships where ownership.mustAppear {
            for name in ownership.owners.sorted() {
                let owner = try #require(byName[name], "소유 파일 \(name) 이 없다")
                #expect(Self.numberedLines(owner.text).contains { ownership.match.hits($0.1) },
                        "\(name) 에서 \(ownership.match.literal) 를 찾지 못했다 — 소유 검사가 공허하다")
            }
        }

        let probe = try #require(byName["LoginHTTPSProbe.swift"])
        let bodyChecks = Self.requestBodyOffenses(probe)
        #expect(bodyChecks.isEmpty, "요청 본문 검사 형태가 어긋났다: \(bodyChecks.joined(separator: ", "))")
    }

    /// 두 노출 접근자는 라이브러리 소스 전체에서 판독 파일과 토큰 갱신기 밖에 없다.
    @Test func revealedAccessorsStayWithTheRefresher() throws {
        let sources = try Self.files(under: "Sources/CCLaneKit")
        #expect(sources.count >= 100, "라이브러리 소스를 다 찾지 못했다 — 스캔 배선이 끊겼다: \(sources.count)")
        let found = Self.revealedOffenses(sources)
        #expect(found.isEmpty, "노출 접근자가 정해진 파일 밖에 있다: \(found.joined(separator: ", "))")
        for owner in Self.revealedOwners {
            let file = try #require(sources.first { $0.name == owner }, "소유 파일 \(owner) 이 없다")
            for name in Self.revealedAccessors {
                #expect(Self.containsToken(file.text, name), "\(owner) 에서 \(name) 를 찾지 못했다 — 검사가 공허하다")
            }
        }
    }

    @Test func revealedAccessorCheckFires() {
        for name in Self.revealedAccessors {
            let stray = SourceFile(name: "UsageCollector.swift", text: "let t = credential." + name)
            #expect(!Self.revealedOffenses([stray]).isEmpty, "\(name) 가 발화하지 않았다")
            let owned = SourceFile(name: "OAuthTokenRefresher.swift", text: "let t = credential." + name)
            #expect(Self.revealedOffenses([owned]).isEmpty, "\(name) 가 소유 파일에서 오탐했다")
        }
        let longer = SourceFile(name: "UsageCollector.swift", text: "let t = revealed" + "BytesCount")
        #expect(Self.revealedOffenses([longer]).isEmpty)
    }

    @Test func wireTokensAreTheFourValues() {
        #expect(LoginToken.allCases.map(\.rawValue) == ["ok", "logged_out", "revoked", "misconfigured"])
    }

    @Test func legacyKeychainMembersReadNoSecret() throws {
        let text = try String(contentsOf: Self.root.appendingPathComponent(Self.legacyFile), encoding: .utf8)
        let found = Self.legacyOffenses(text)
        #expect(found.isEmpty, "keychain 네이티브 파일의 판정기 멤버가 어긋났다: \(found.joined(separator: ", "))")
    }

    @Test func refreshTestsReachNoLiveSurface() throws {
        let tests = try Self.files(under: Self.testDirectory, excluding: [Self.gateFileName])
        #expect(tests.count >= 10, "판정기 시험을 다 찾지 못했다 — 스캔 배선이 끊겼다: \(tests.count)")
        #expect(!tests.contains { $0.name == Self.gateFileName })
        let found = tests.flatMap { Self.offenses($0, Self.testRules) + Self.staticOnlyOffenses($0) }
        #expect(found.isEmpty, "판정기 시험이 금지된 호출 모양을 담고 있다: \(found.joined(separator: ", "))")
    }

    // MARK: - 경계 매처

    /// 트리의 엔진 주입 게이트가 경계 계약으로 고정한 경우들을 그대로 옮긴다.
    @Test func boundaryMatcherAgreesWithTheEngineGate() {
        #expect(Self.containsToken("let h = getenv(\"HOME\")", "getenv"))
        #expect(!Self.containsToken("let x = mygetenv(1)", "getenv"))
        #expect(!Self.containsToken("func getenvironment() {}", "getenv"))
        #expect(Self.containsToken("let e = environ", "environ"))
        #expect(!Self.containsToken("private let environment: KeychainEnvironment", "environ"))
        #expect(!Self.containsToken("self.environment = environment", "environ"))
    }

    @Test func matchModesSplitWhereSubstringsWouldMislead() {
        let task = Match.leading("Ta" + "sk {")
        #expect(task.hits("        Ta" + "sk { await work() }"))
        #expect(!task.hits("group.addTa" + "sk { await work() }"))
        let timer = Match.token("Ti" + "mer")
        #expect(timer.hits("let t = Ti" + "mer(timeInterval: 1, repeats: false) { _ in }"))
        #expect(!timer.hits("let s: DispatchSourceTi" + "mer = DispatchSource.makeTi" + "merSource()"))
        let quoted = Match.substring("\"cla" + "ude\"")
        #expect(quoted.hits("let name = \"cla" + "ude\""))
        #expect(!quoted.hits("case cla" + "udeAiOauth = \"cla" + "udeAiOauth\""))
        let body = Match.token("http" + "Body")
        #expect(body.hits("request.http" + "Body = data"))
        #expect(!body.hits("request.http" + "BodyStream = nil"))
        let process = Match.token("Pro" + "cess")
        #expect(process.hits("let p = Pro" + "cess()"))
        #expect(process.hits("try Pro" + "cess.run(url, arguments: [])"))
        #expect(process.hits("let child: Pro" + "cess"))
        #expect(!process.hits("let n = Pro" + "cessInfo.processInfo.processorCount"))
        let stat = Match.pattern(Self.statCall)
        #expect(stat.hits("let rc = st" + "at(path, &info)"))
        #expect(!stat.hits("let rc = lst" + "at(path, &info)"))
        #expect(!stat.hits("let rc = fst" + "at(fd, &info)"))
        let prefix = Match.leading("Sec" + "Item")
        #expect(prefix.hits("SecItem" + "CopyMatching(query, &result)"))
        #expect(!prefix.hits("guard status != errSecItem" + "NotFound else { return }"))
    }

    // MARK: - 쌍둥이: 금지 목록이 실제로 발화한다

    /// 규칙의 리터럴을 담은 합성 줄. 경계 규칙이 걸리도록 앞뒤를 비식별자로 둔다.
    private static func sample(for match: Match) -> String? {
        switch match {
        case .substring(let literal), .token(let literal):
            return "let v = " + literal + " "
        case .leading(let literal):
            return "let v = " + literal + "Tail"
        case .pattern:
            return nil
        }
    }

    @Test func everyProductionRuleFires() {
        for rule in Self.productionRules {
            guard let line = Self.sample(for: rule.match) else { continue }
            let file = SourceFile(name: "LoginSynthetic.swift", text: line)
            #expect(!Self.offenses(file, [rule]).isEmpty, "\(rule.match.literal) 가 발화하지 않았다")
        }
        for name in Self.homeDirectoryNames {
            let file = SourceFile(name: "LoginSynthetic.swift", text: "let u = " + name + "()")
            #expect(!Self.offenses(file, Self.productionRules).isEmpty, "\(name) 가 발화하지 않았다")
        }
        let patterned = [
            "let u = URL." + "home" + "Directory",
            "let u = FileManager.default.urls(for: ." + "library" + "Directory, in: .userDomainMask)",
            "let p = root + \"" + "backups" + "/x\"",
        ]
        for line in patterned {
            let file = SourceFile(name: "LoginSynthetic.swift", text: line)
            #expect(!Self.offenses(file, Self.productionRules).isEmpty, "\(line) 가 발화하지 않았다")
        }
    }

    @Test func productionShapesNamedByTheGateFire() {
        func fires(_ name: String, _ line: String) -> Bool {
            !Self.offenses(SourceFile(name: name, text: line), Self.productionRules).isEmpty
        }
        #expect(fires("LoginJudge.swift", "try Pro" + "cess.run(url, arguments: [])"))
        #expect(fires("LoginJudge.swift", "let s = SecItem" + "CopyMatching(query as CFDictionary, &item)"))
        #expect(fires("LoginJudge.swift", "let s = SecKeychain" + "FindGenericPassword(nil, 0, nil)"))
        #expect(!fires("LoginJudge.swift", "if status == errSecItem" + "NotFound { return nil }"))
        #expect(fires("LoginJudge.swift", "        defa" + "ult:"))
        #expect(fires("LoginJudge.swift", "        @unknown defa" + "ult:"))
        for exempt in ["LoginRemoteProbe.swift", "LoginPlaintextStorePresence.swift", "LoginCredentialAccessCheck.swift"] {
            #expect(!fires(exempt, "        defa" + "ult:"))
        }
        for anyFile in ["LoginJudge.swift", "LoginRemoteProbe.swift"] {
            #expect(fires(anyFile, "        ca" + "se _:"))
            #expect(fires(anyFile, "        ca" + "se _ where code > 0:"))
            #expect(fires(anyFile, "        ca" + "se let _:"))
        }
        #expect(!fires("LoginJudge.swift", "        case _value:"))
        #expect(fires("LoginJudge.swift", "request.http" + "Body = Data()"))
        #expect(!fires("LoginHTTPSProbe.swift", "request.http" + "Body == nil"))
        #expect(fires("LoginJudge.swift", "let child = Ta" + "sk { await probe() }"))
    }

    @Test func ownershipCheckFires() {
        let stray = [
            SourceFile(name: "LoginJudge.swift", text: "let source = Dispatch" + "Source.makeTimerSource()"),
            SourceFile(name: "LoginJudge.swift", text: "let rc = st" + "at(path, &info)"),
            SourceFile(name: "LoginJudge.swift", text: "let s = URL" + "SessionConfiguration.ephemeral"),
            SourceFile(name: "LoginCarry.swift", text: "let decoder = JSON" + "Decoder()"),
            SourceFile(name: "LoginJudges.swift", text: "let t = \"logged" + "_out\""),
            SourceFile(name: "LoginJudge.swift", text: "let c = LoginCarry" + "(token: .ok)"),
            SourceFile(name: "LoginJudge.swift", text: "import Crypto" + "Kit"),
        ]
        for file in stray {
            #expect(!Self.ownershipOffenses([file]).isEmpty, "\(file.text) 가 발화하지 않았다")
        }
        let owned = [
            SourceFile(name: "LoginKeychainRelay.swift", text: "let source = Dispatch" + "Source.makeTimerSource()"),
            SourceFile(name: "LoginPlaintextStorePresence.swift", text: "let rc = st" + "at(path, &info)"),
            SourceFile(name: "LoginJudge.swift", text: "let rc = lst" + "at(path, &info)"),
            SourceFile(name: "LoginSlotNaming.swift", text: "import Crypto" + "Kit"),
            SourceFile(name: "LoginRefreshCredential.swift", text: "import Crypto" + "Kit"),
        ]
        for file in owned {
            #expect(Self.ownershipOffenses([file]).isEmpty, "\(file.text) 가 오탐했다")
        }
    }

    @Test func requestBodyFormCheckFires() {
        let good = SourceFile(name: "LoginHTTPSProbe.swift", text: """
            static func preflight\u{41}ccepts(_ request: URLRequest) -> Bool {
                request.http\u{42}ody == nil && request.http\u{42}odyStream == nil
            }
            """)
        #expect(Self.requestBodyOffenses(good).isEmpty)
        let outside = SourceFile(name: "LoginHTTPSProbe.swift", text: """
            static func preflight\u{41}ccepts(_ request: URLRequest) -> Bool {
                request.http\u{42}odyStream == nil
            }
            let ok = request.http\u{42}ody == nil
            """)
        #expect(!Self.requestBodyOffenses(outside).isEmpty)
        let assigned = SourceFile(name: "LoginHTTPSProbe.swift", text: """
            static func preflight\u{41}ccepts(_ request: URLRequest) -> Bool {
                request.http\u{42}ody == nil && request.http\u{42}odyStream == nil
            }
            func build() { request.http\u{42}ody = Data() }
            """)
        #expect(!Self.requestBodyOffenses(assigned).isEmpty)
    }

    @Test func legacyMemberCheckFires() {
        let sealed = """
            static func decrypt\u{41}ccess(ofItemRef ref: CFTypeRef) throws(KeychainError) -> Int {
                guard CFGetTypeID(ref) == SecKeychainItemGetType\u{49}D() else { throw .x }
                let v = withUserInteraction\u{44}isabled { SecKeychainItemCopy\u{41}ccess(item, &access) }
                return v
            }
            static func defaultKeychain\u{50}ath() throws(KeychainError) -> String {
                withUserInteraction\u{44}isabled { SecKeychainCopy\u{44}efault(&keychain) }
            }
            static func withUserInteraction\u{44}isabled<T>(_ body: () -> T) -> T { body() }
            """
        #expect(Self.legacyOffenses(sealed).isEmpty)

        let leaked = sealed.replacingOccurrences(
            of: "return v", with: "_ = SecAccessCopy" + "ACLList(access, &list)\n    return v")
        #expect(!Self.legacyOffenses(leaked).isEmpty)

        let doubled = sealed + "\nstatic func defaultKeychain" + "Path() -> String { \"\" }"
        #expect(!Self.legacyOffenses(doubled).isEmpty)

        for name in Self.legacySecretReads {
            #expect(!Self.legacyOffenses(sealed + "\nlet s = " + name).isEmpty, "\(name) 가 발화하지 않았다")
        }
    }

    @Test func everyTestRuleFires() {
        for rule in Self.testRules {
            guard let line = Self.sample(for: rule.match) else { continue }
            let file = SourceFile(name: "LoginSyntheticTests.swift", text: line)
            #expect(!Self.offenses(file, [rule]).isEmpty, "\(rule.match.literal) 가 발화하지 않았다")
        }
        func staticFires(_ line: String) -> Bool {
            !Self.staticOnlyOffenses(SourceFile(name: "LoginSyntheticTests.swift", text: line)).isEmpty
        }
        #expect(staticFires("let p: LoginHTTPS" + "Probe = .init()"))
        #expect(staticFires("let p = LoginHTTPS" + "Probe(timeout: .seconds(10))"))
        #expect(staticFires("let c = LoginKeychain" + "AccessCheck(keychainPath: path)"))
        #expect(staticFires("let s = LoginFileStat" + "Presence()"))
        #expect(staticFires("let r = LoginHTTPS" + "Probe.makeRequestX(bearer)"))
        #expect(!staticFires("let r = LoginHTTPS" + "Probe.makeRequest(bearer)"))
        #expect(!staticFires("let v = LoginKeychain" + "AccessCheck.classify(decryptApplications: nil, partitions: nil)"))
        #expect(!staticFires("let v = LoginFileStat" + "Presence.classify(errno: 2)"))
        let judges = SourceFile(name: "LoginSyntheticTests.swift", text: "let j = Login" + "Judges.production()")
        #expect(!Self.offenses(judges, Self.testRules).isEmpty)
        let member = SourceFile(name: "LoginSyntheticTests.swift", text: "let o = blob.cla" + "udeAiOauth")
        #expect(Self.offenses(member, Self.testRules).isEmpty)
    }
}
