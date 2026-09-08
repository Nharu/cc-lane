import Testing
import Foundation
@testable import CCLaneKit

/// 엔진이 자기 루트를 프로세스 환경에서 해석하지 않는다는 **소스 레벨** 게이트.
///
/// **이 스위트가 존재하는 이유는 프리빌드 가드가 정상 개발 흐름에서 돌지 않기 때문이다.**
/// `EngineGuards` 는 프리빌드 커맨드라 입력 파일을 선언할 수 없고, 그래서 llbuild 가 재실행
/// 여부를 판정할 서명을 갖지 못한다. 실측된 트리거는 셋뿐이다 — 빌드 디렉터리가 비었거나,
/// 직전 빌드가 실패했거나, 타깃의 소스 파일 **목록**이 바뀔 때. 기존 엔진 파일을 **내용만**
/// 고치는 편집은 그 셋 중 어디에도 해당하지 않으므로 가드가 한 번도 불리지 않고, 위반이
/// 산출물에 들어간 뒤 파일이 추가·삭제될 때까지 잠복한다. 그 흐름(엔진 파일을 고치고 테스트를
/// 돌린다)이 가드가 존재하는 유일한 이유인 시나리오와 정확히 겹친다.
///
/// 이 스위트는 그 배선에 기대지 않는다 — 테스트로 실행되므로 빌드 디렉터리의 온도와 무관하게
/// 매번 돈다. 근본 수리(프리빌드를 입력·출력을 선언하는 빌드 커맨드로 바꾸는 것)는 플러그인
/// 진입점과 패키지 매니페스트를 요구하므로 이 슬라이스 밖이고, 여기서 닫는 것은 노출이다.
///
/// **정규식의 사본이 아니라 불변식으로 쓴다.** 가드의 패턴을 베끼면 가드가 놓치는 것을 이
/// 게이트도 똑같이 놓치면서 초록을 준다. 대신 이름의 **부재**를 파일 전체에 대해 단언하면
/// 줄바꿈으로 나눈 체이닝처럼 줄 단위 스캐너가 원리적으로 볼 수 없는 형태까지 함께 덮인다.
///
/// **그 원칙은 한 번 깨졌고, 깨진 자리를 여기 적어 둔다.** 앞 판본의 `ProcessInfo` 절반이
/// 가드의 면제 논리를 문장 단위로 옮겨 적어 「이 줄 어딘가에 안전 멤버 이름이 있으면 면제」가
/// 됐고, 그래서 가드가 놓치는 형태를 이 게이트도 똑같이 놓치면서 초록을 줬다. 지금은 두 층의
/// **판정 근거를 다르게** 둔다 — 가드는 안전 형태를 덮고 남은 잔여에서 이름을 찾는 뺄셈이고,
/// 이 게이트는 출현마다 그 뒤를 직접 걸어 안전 소비를 요구하는 전진 검사다(아래
/// ``consumesSafeMember(_:from:)``). 같아야 하는 것은 면제 **목록**뿐이고 그 의무는 아래
/// `safeProcessInfoMembers` 에 적혀 있다.
///
/// **경계는 가드가 실제로 강제하는 것에 맞춘다** — 여섯째 패턴은 엔진 모드에서만 발화하고
/// 매니페스트가 테스트 타깃에 테스트 모드를 주므로, 강제되는 경계는 「엔진 타깃 안」이다.
/// 그래서 이 스위트는 `Tests/` 를 스캔하지 않으며, 이 파일 자신이 금지된 이름들을 리터럴로
/// 담고 있는 것도 같은 경계 덕분이다.
struct EngineInjectionGateTests {
    /// 정당한 용례가 없는 C 환경 접근자.
    ///
    /// **부분 문자열이 아니라 토큰으로 재야 한다** — 이 엔진의 keychain 어댑터는 주입받는
    /// 프로퍼티 이름이 `environment` 이고, 부분 문자열로 재면 그 정당한 이름이 곧바로 걸려
    /// 게이트가 첫 실행부터 거짓 실패한다.
    ///
    /// POSIX 전역 `environ` 은 여기 없다 — `posix_spawn` 에 자식의 환경으로 넘기는 정당한
    /// 용례가 다른 브랜치의 엔진 소스에 실재하고, 특정 변수를 읽으려면 결국 `getenv` 를 거친다.
    private static let bannedTokens = ["getenv", "setenv", "putenv", "unsetenv"]

    /// `ProcessInfo` 인스턴스를 그 자리에서 소비하는 안전한 멤버. 이 형태는 인스턴스가 살아남지
    /// 않으므로 `.environment` 로 이어질 수 없다. **가드 스크립트의 면제 목록과 같은 값이어야
    /// 한다** — 두 층이 갈라지면 한쪽이 통과시키는 것을 다른 쪽이 막아 빌드가 설명 없이 깨진다.
    /// 같아야 하는 것은 이 **목록**뿐이고, 목록을 어떻게 적용하는지는 두 층이 일부러 다르다
    /// (아래 ``consumesSafeMember(_:from:)``).
    private static let safeProcessInfoMembers = [
        "processIdentifier", "processName", "processorCount", "activeProcessorCount",
        "physicalMemory", "systemUptime", "hostName", "globallyUniqueString",
        "operatingSystemVersion", "operatingSystemVersionString", "thermalState",
        "isLowPowerModeEnabled",
    ]

    @Test func engineSourcesResolveNoRootFromTheProcessEnvironment() throws {
        let engineRoot = DifferentialFixtures.repositoryRoot
            .appendingPathComponent("Sources/CCLaneKit", isDirectory: true)
        let files = try Self.swiftFiles(under: engineRoot)
        #expect(!files.isEmpty, "엔진 소스를 하나도 찾지 못했다 — 스캔 배선이 끊겼다")

        var offenders: [String] = []
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for (number, line) in Self.numberedLines(text) {
                for token in Self.bannedTokens where Self.containsToken(line, token) {
                    offenders.append("\(Self.relativePath(file)):\(number) [\(token)]")
                }
                if Self.hasUnexemptedProcessInfoUse(line) {
                    offenders.append("\(Self.relativePath(file)):\(number) [ProcessInfo]")
                }
            }
        }
        #expect(offenders.isEmpty,
                "엔진 소스가 프로세스 환경을 읽는 이름을 담고 있다: \(offenders.joined(separator: ", "))")
    }

    /// 그 줄에 **면제되지 않은** `ProcessInfo` 출현이 있는가.
    ///
    /// 별칭(`let pi = ProcessInfo.processInfo`)은 안전 멤버로 끝나지 않으므로 별칭이 만들어지는
    /// 그 줄에서 걸린다. 그래서 다음 줄의 환경 조회를 볼 필요가 없고, 줄바꿈으로 나눈
    /// 체이닝도 첫 줄에서 걸린다.
    ///
    /// **면제가 걸리는 단위는 줄이 아니라 출현이다.** 「이 줄 어딘가에 안전 멤버 이름이 있는가」로
    /// 재면 위반과 안전 이름을 같은 줄에 적는 것만으로 위반이 통째로 면제되고, 그렇게 통과하는
    /// 형태에는 우회 의도가 필요하지 않다 — 한 줄에 두 선언, 후행 주석 하나, 호스트명과 홈 경로를
    /// 함께 찍는 로그 한 줄이 전부 그렇다. 그래서 출현마다 따로 판정한다.
    static func hasUnexemptedProcessInfoUse(_ line: String) -> Bool {
        tokenRanges(line, "ProcessInfo").contains { !consumesSafeMember(line, from: $0.upperBound) }
    }

    /// 그 출현이 제자리에서 안전한 멤버로 소비되는가 — `.processInfo.<안전 멤버>` 가 **같은 줄에서**
    /// 곧바로 이어지는가.
    ///
    /// **가드의 술어를 옮겨 적지 않는다.** 가드는 안전 형태를 길이 보존으로 덮고 남은 잔여에서
    /// 이름을 찾는 뺄셈이고, 이쪽은 출현마다 그 뒤를 걸어 의무를 요구하는 전진 검사다. 정규식을
    /// 베끼지 않으므로 그 정규식의 결함이 이쪽으로 복제되지 않고, 식별자를 최대 길이로 읽어
    /// 경계를 얻으므로 안전 이름의 접미 확장(`processorCountX`)이 면제로 새지 않는다.
    ///
    /// 공백은 스페이스와 탭만 건너뛴다. 줄바꿈까지 건너뛰면 줄 단위 가드가 잡는 줄바꿈 체이닝을
    /// 이쪽만 통과시켜, 가드가 막는 것을 게이트가 초록으로 덮는 방향으로 두 층이 갈라진다.
    ///
    /// **남는 대가는 적어 둔다.** 두 층이 같아야 하는 것은 면제 **목록**이므로(`safeProcessInfoMembers`
    /// 의 의무) 그 목록 자체가 틀리면 판정 방식을 아무리 갈라 두어도 두 층이 함께 틀린다. 그 축을
    /// 드는 것은 판정 논리가 아니라 아래 ``theGateDoesNotFireOnLegitimateNames`` 와
    /// `Scripts/test-guards.sh` 의 오탐 팔들, 그리고 엔진 소스 전수 스캔이다.
    private static func consumesSafeMember(_ line: String, from start: String.Index) -> Bool {
        var cursor = start
        func skipBlanks() {
            while cursor < line.endIndex, line[cursor] == " " || line[cursor] == "\t" {
                cursor = line.index(after: cursor)
            }
        }
        func take(_ character: Character) -> Bool {
            guard cursor < line.endIndex, line[cursor] == character else { return false }
            cursor = line.index(after: cursor)
            return true
        }
        func takeIdentifier() -> String {
            let begin = cursor
            while cursor < line.endIndex, isIdentifierCharacter(line[cursor]) {
                cursor = line.index(after: cursor)
            }
            return String(line[begin..<cursor])
        }
        skipBlanks()
        guard take(".") else { return false }
        skipBlanks()
        guard takeIdentifier() == "processInfo" else { return false }
        skipBlanks()
        guard take(".") else { return false }
        skipBlanks()
        return safeProcessInfoMembers.contains(takeIdentifier())
    }

    /// 위 게이트의 계측기가 실제로 발화한다 — 리포트가 적은 우회 형태 각각에 대해.
    ///
    /// 공허하게 통과하는 게이트는 게이트가 아니다. 위 스위트는 오늘 위반이 0건이라 항상
    /// 초록인데, 그것이 「검사가 동작한다」가 아니라 「검사가 아무것도 보지 않는다」여도 같은
    /// 색이 나온다. 이 테스트가 그 둘을 가른다.
    ///
    /// **뒤 넷은 「같은 줄에 안전 멤버 이름이 있는」 축이다.** 앞 여섯은 전부 그 축을 한 건도
    /// 덮지 않아서, 면제가 줄 전체에 걸려 있던 동안에도 이 테스트는 초록이었다. 그중 마지막은
    /// 이름 경계까지 함께 든다 — 안전 이름의 접미 확장은 안전 이름이 아니므로, 면제 판정이
    /// 식별자를 끝까지 읽지 않고 접두 일치로 내려앉는 순간 그 형태가 면제로 샌다.
    @Test func theTokenScannerFiresOnEveryKnownEscape() {
        let escapes: [(String, String)] = [
            ("2단 별칭", "let pi = ProcessInfo.processInfo"),
            ("C 경로", "let h = String(cString: getenv(\"HOME\")!)"),
            ("C 경로(strdup)", "let d = strdup(getenv(\"HOME\"))"),
            ("직접 초기화", "let h = ProcessInfo().environment[\"HOME\"]"),
            ("줄바꿈 분할 첫 줄", "let h = ProcessInfo"),
            ("인접 형태", "let h = ProcessInfo.processInfo.environment[\"HOME\"]"),
            ("한 줄 두 선언",
             #"let n = ProcessInfo.processInfo.processorCount, h = ProcessInfo.processInfo.environment["HOME"]"#),
            ("후행 주석",
             #"let h = ProcessInfo.processInfo.environment["HOME"] // mirrors ProcessInfo.processInfo.processName"#),
            ("보간 로그",
             #"log("host=\(ProcessInfo.processInfo.hostName) home=\(ProcessInfo.processInfo.environment["HOME"] ?? ""))")"#),
            ("안전 이름 접미 확장", "let n = ProcessInfo.processInfo.processorCountX"),
        ]
        for (label, sample) in escapes {
            let hit = Self.bannedTokens.contains { Self.containsToken(sample, $0) }
                || Self.hasUnexemptedProcessInfoUse(sample)
            #expect(hit, "\(label) 형태를 게이트가 놓쳤다")
        }
    }

    /// 정당한 이름을 잡지 않는다. 이 팔이 뒤집히면 위 게이트가 엔진 전체에 대해 거짓 실패하므로,
    /// 오탐 0 이라는 성질을 여기서 별도로 고정한다.
    ///
    /// 아래 셋째·넷째는 **다른 브랜치의 엔진 소스에 실재하는 줄**이다 — 면제하지 않으면 그
    /// 브랜치가 머지되는 순간 이 게이트가 빌드를 막는다. 실측으로 찾은 사례라 여기 고정한다.
    ///
    /// 마지막 둘은 면제를 출현 단위로 좁히면서 새로 하중이 생긴 자리다 — 한 줄에 안전 소비가
    /// **여럿** 있어도 전부 면제돼야 하고, 모듈 한정자가 앞에 붙어도 그 뒤가 안전 소비면 면제다.
    @Test func theGateDoesNotFireOnLegitimateNames() {
        let benign = [
            "private let environment: KeychainEnvironment",
            "let arguments = [slot.account, environment.keychainPath]",
            "                 pid: Int32 = ProcessInfo.processInfo.processIdentifier) {",
            "let spawnRc = posix_spawn(&pid, launchPath, &fileActions, &attr, argv, environ)",
            "let n = ProcessInfo.processInfo.processorCount",
            "let n = ProcessInfo.processInfo.processorCount, m = ProcessInfo.processInfo.physicalMemory",
            "let n = Foundation.ProcessInfo.processInfo.activeProcessorCount",
        ]
        for sample in benign {
            for token in Self.bannedTokens {
                #expect(!Self.containsToken(sample, token),
                        "\(token.debugDescription) 가 \(sample.debugDescription) 에 오탐했다")
            }
            #expect(!Self.hasUnexemptedProcessInfoUse(sample),
                    "ProcessInfo 규칙이 \(sample.debugDescription) 에 오탐했다")
        }
    }

    /// 토큰 경계 자체의 계약을 고정한다.
    ///
    /// **계측기를 직접 재는 이유가 있다.** 금지 목록이 좁아진 뒤로는 그 이름들이 정당한 식별자의
    /// 부분 문자열로 우연히 나타나지 않아서, 위 오탐 테스트만으로는 경계 논리를 부분 문자열
    /// 검사로 바꿔도 빨개지지 않는다(실측으로 확인했다). 그러면 경계 논리는 검사받지 않는 코드가
    /// 되고, `environ` 처럼 정당한 이름의 진부분 문자열인 이름을 나중에 목록에 더하는 순간
    /// 게이트가 엔진 전체에 대해 거짓 실패한다. 그 회귀를 여기서 막는다.
    @Test func tokenMatchingUsesIdentifierBoundaries() {
        #expect(Self.containsToken("let h = getenv(\"HOME\")", "getenv"))
        #expect(!Self.containsToken("let x = mygetenv(1)", "getenv"))
        #expect(!Self.containsToken("func getenvironment() {}", "getenv"))
        #expect(Self.containsToken("let e = environ", "environ"))
        #expect(!Self.containsToken("private let environment: KeychainEnvironment", "environ"))
        #expect(!Self.containsToken("self.environment = environment", "environ"))
    }

    /// vault 코드가 시크릿 store 프로토콜을 서명에 갖지 않는다.
    ///
    /// **런타임 단언으로는 이 성질을 지킬 수 없다.** 캡처 흐름이 그 프로토콜을 받지 않으므로
    /// 테스트가 만든 더블은 피검 경로에 도달할 방법이 없고, 도달하지 않는 객체를 읽는 단언은
    /// 무엇을 하든 값이 바뀌지 않는 항진식이다. 반대로 이 게이트는 **선택 인자 추가까지** 잡는다
    /// — 기본값이 있는 인자를 더하면 런타임 단언은 그 인자를 넘기지 않으므로 여전히 초록이지만,
    /// 서명에 이름이 등장하는 순간 여기서 걸린다.
    @Test func vaultSourcesTakeNoSecretStoreProtocol() throws {
        let vaultRoot = DifferentialFixtures.repositoryRoot
            .appendingPathComponent("Sources/CCLaneKit/Vault", isDirectory: true)
        let files = try Self.swiftFiles(under: vaultRoot)
        #expect(!files.isEmpty, "vault 소스를 하나도 찾지 못했다 — 스캔 배선이 끊겼다")

        var offenders: [String] = []
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for line in Self.lines(in: text, containingToken: Self.secretStoreProtocol) {
                offenders.append("\(Self.relativePath(file)):\(line)")
            }
        }
        #expect(offenders.isEmpty,
                "vault 소스가 시크릿 store 프로토콜 이름을 담고 있다: \(offenders.joined(separator: ", "))")
    }

    /// 위 게이트가 「그 이름이 이 레포에 아예 없어서」 통과하는 것이 아님을 보인다.
    @Test func theSecretStoreGateIsNotVacuous() throws {
        let declaration = DifferentialFixtures.repositoryRoot
            .appendingPathComponent("Sources/CCLaneKit/Keychain/KeychainStore.swift")
        let text = try String(contentsOf: declaration, encoding: .utf8)
        #expect(!Self.lines(in: text, containingToken: Self.secretStoreProtocol).isEmpty,
                "프로토콜 선언 파일에서 그 이름을 찾지 못했다 — 게이트가 공허하다")
    }

    /// 위 스위트가 부재를 단언하는 이름. 이 파일이 그 리터럴을 담을 수 있는 것은 스캔 경계가
    /// `Sources/CCLaneKit/Vault` 이기 때문이며, 같은 트리의 레거시 키 게이트와 같은 사정이다.
    private static let secretStoreProtocol = "KeychainStore"

    // MARK: - 토큰 스캐너

    /// 1-기반 줄 번호가 붙은 줄.
    static func numberedLines(_ text: String) -> [(Int, String)] {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .enumerated()
            .map { ($0.offset + 1, String($0.element)) }
    }

    /// `text` 안에서 `token` 이 **식별자 전체**로 나타나는 1-기반 줄 번호.
    static func lines(in text: String, containingToken token: String) -> [Int] {
        numberedLines(text).filter { containsToken($0.1, token) }.map(\.0)
    }

    static func containsToken(_ line: String, _ token: String) -> Bool {
        !tokenRanges(line, token).isEmpty
    }

    /// `line` 안에서 `token` 이 **식별자 전체**로 나타나는 범위 전부.
    ///
    /// 경계 논리를 한 자리에 두고 `containsToken` 과 출현 단위 판정이 함께 쓴다 — 둘로 나누면
    /// 한쪽만 고치는 편집이 두 검사를 조용히 어긋나게 한다.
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

    private static func isIdentifierCharacter(_ character: Character) -> Bool {
        character.isASCII && (character.isLetter || character.isNumber || character == "_")
    }

    private static func swiftFiles(under root: URL) throws -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: nil
        ) else {
            return []
        }
        return enumerator.compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" }
            .sorted { $0.path < $1.path }
    }

    private static func relativePath(_ url: URL) -> String {
        let root = DifferentialFixtures.repositoryRoot.path
        guard url.path.hasPrefix(root + "/") else { return url.path }
        return String(url.path.dropFirst(root.count + 1))
    }
}
