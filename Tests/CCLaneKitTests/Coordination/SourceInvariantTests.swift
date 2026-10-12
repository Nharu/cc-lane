import Testing
import Foundation
import CCLaneKit

/// 소스 자체를 대상으로 하는 불변식 검사.
///
/// 여기서 재는 것들은 런타임에 관측되지 않는다 — `default:` 절이 하나 생기면 새 케이스가 조용히
/// 기존 분기로 접히고, 그 접힘은 어떤 값도 틀리게 만들지 않으면서 "새 케이스를 처리했는가"라는
/// 질문만 사라지게 한다. 그래서 판정 대상이 동작이 아니라 텍스트다.
@Suite struct SourceInvariantTests {
    private var coordinationDirectory: URL {
        packageRootDirectory()
            .appendingPathComponent("Sources")
            .appendingPathComponent("CCLaneKit")
            .appendingPathComponent("Coordination")
    }

    /// 차용 소스. 기록 단계·거부 사유가 모두 닫힌 열거라 조율 디렉터리와 같은 금지를 받는다.
    private var borrowDirectory: URL {
        packageRootDirectory()
            .appendingPathComponent("Sources")
            .appendingPathComponent("CCLaneKit")
            .appendingPathComponent("Borrow")
    }

    /// 닫힌 열거 금지가 걸리는 디렉터리들.
    private var closedEnumDirectories: [URL] { [coordinationDirectory, borrowDirectory] }

    private func swiftFiles(in directory: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func source(_ name: String) throws -> String {
        try String(contentsOf: coordinationDirectory.appendingPathComponent(name), encoding: .utf8)
    }

    /// `case` 패턴 줄에 등장하는 열거 케이스 토큰.
    ///
    /// **케이스마다 별도의 줄을 요구하지 않는다.** 같은 동작을 갖는 케이스를 한 줄에 묶어 적는
    /// 형태(`case .a, .b:`)가 이 소스의 정상 형태이고, 줄 단위로 `case .이름` 문자열을 찾는 술어는
    /// 그 형태에서 첫 케이스만 인정한다 — 그러면 검사가 불변식이 아니라 **줄바꿈 스타일**을
    /// 강제하게 되고, 스타일을 맞추려 줄을 쪼개도 지켜지는 불변식은 하나도 늘지 않는다.
    ///
    /// 토큰 경계까지 읽는 이유는 접두 우연 일치 때문이다 — 경계가 없으면 `.cli` 가 `.client` 에
    /// 매치해 실재하지 않는 케이스를 처리된 것으로 센다.
    private func casePatternTokens(in text: String) -> Set<String> {
        var tokens: Set<String> = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("case ") else { continue }
            var rest = Substring(trimmed)
            while let dot = rest.firstIndex(of: ".") {
                let after = rest.index(after: dot)
                let name = rest[after...].prefix { $0.isLetter || $0.isNumber || $0 == "_" }
                if !name.isEmpty { tokens.insert(String(name)) }
                rest = rest[after...]
            }
        }
        return tokens
    }

    /// 검사 대상 디렉터리가 실제로 읽혔는지 먼저 확인한다. 경로가 빗나가면 아래 검사들이 실패가
    /// 아니라 **아무것도 읽지 않은 통과**가 되고, 그것이 이 부류에서 가장 조용한 실패다.
    @Test func coordinationSourcesAreReachableFromTests() throws {
        let files = try swiftFiles(in: coordinationDirectory)
        #expect(files.count >= 10, "조율 소스를 찾지 못했다 — 경로 유도가 빗나갔다: \(coordinationDirectory.path)")
    }

    @Test func borrowSourcesAreReachableFromTests() throws {
        let names = Set(try swiftFiles(in: borrowDirectory).map(\.lastPathComponent))
        for expected in ["BorrowRecord.swift", "BorrowAdmission.swift", "QuotaGroupMap.swift", "BorrowExclusion.swift"] {
            #expect(names.contains(expected), "차용 소스 \(expected) 를 찾지 못했다: \(borrowDirectory.path)")
        }
    }

    /// 닫힌 열거를 스위치하는 엔진 코드에 `default:` 절이 없다.
    ///
    /// 검사 범위를 조율·차용 디렉터리로 좁힌다 — keychain 쪽의 세 `default:`는 스위치 대상이 `Int32`
    /// exit code와 `OSStatus`, 즉 열거가 아니라 **열린 정수 도메인**이라 Swift가 `default:`를
    /// 요구하는 자리다. 소스 전역 0건을 요구하면 그 세 곳 때문에 결정적으로 실패한다.
    @Test func closedEnumSwitchesKeepNoDefaultClause() throws {
        var offenders: [String] = []
        for directory in closedEnumDirectories {
            for file in try swiftFiles(in: directory) {
                let text = try String(contentsOf: file, encoding: .utf8)
                for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
                where line.trimmingCharacters(in: .whitespaces).hasPrefix("default:") {
                    offenders.append("\(file.lastPathComponent):\(index + 1)")
                }
            }
        }
        #expect(offenders.isEmpty, "조율·차용 소스에 default: 절이 있다 — 새 케이스가 조용히 접힌다: \(offenders)")
    }

    /// 와일드카드 갈래 `case _:` 도 `default:` 와 같은 접힘이다. 철자만 바꾼 우회를 막는다.
    @Test func closedEnumSwitchesKeepNoWildcardCase() throws {
        var offenders: [String] = []
        for directory in closedEnumDirectories {
            for file in try swiftFiles(in: directory) {
                let text = try String(contentsOf: file, encoding: .utf8)
                for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                    let compact = line.filter { !$0.isWhitespace }
                    if compact.hasPrefix("case_:") { offenders.append("\(file.lastPathComponent):\(index + 1)") }
                }
            }
        }
        #expect(offenders.isEmpty, "조율·차용 소스에 case _: 갈래가 있다 — 새 케이스가 조용히 접힌다: \(offenders)")
    }

    /// 차용 의도 셋이 각각 조정자의 스위치 지점 다섯 곳 이상에 착지했다 — 실행 경로, 실패 경로, 큐 축약,
    /// 레인 귀속, 사이드카 slug. 마이그레이션 검사와 같은 이유로 텍스트를 잰다.
    @Test func borrowIntentsReachEveryEngineSwitch() throws {
        let lines = try source("MutationCoordinator.swift")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("case ") }
        for intent in ["borrow", "unborrow", "reconcileBorrow"] {
            let sites = lines.filter { casePatternTokens(in: $0).contains(intent) }
            #expect(sites.count >= 5, "\(intent) 를 다루는 스위치 지점이 \(sites.count)곳뿐이다: \(sites)")
        }
    }

    /// 감사 행위자 열거의 **모든** 케이스가 망라적 스위치에 등장한다.
    @Test func auditActorSwitchEnumeratesEveryCase() throws {
        let tokens = casePatternTokens(in: try source("Audit.swift"))
        for actor in AuditActor.allCases {
            #expect(tokens.contains(actor.rawValue),
                    "AuditActor.\(actor.rawValue)가 망라적 스위치에 없다")
        }
        #expect(AuditActor.allCases.contains(.unattended))
    }

    /// 변형 의도 열거의 마이그레이션 케이스가 엔진의 모든 스위치 지점에 착지했다.
    ///
    /// 케이스를 더하면 그 지점들이 **컴파일 에러가 되는 것**이 일차 안전장치이고, 이 검사는 그
    /// 안전장치가 `default:` 도입으로 무력화되지 않았음을 텍스트로 확인한다.
    @Test func mutationIntentMigrateCaseReachesEveryEngineSwitch() throws {
        let text = try source("MutationCoordinator.swift")
        let sites = text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("case ") && casePatternTokens(in: $0).contains("migrate") }
        #expect(sites.count >= 5,
                """
                마이그레이션 케이스를 다루는 스위치 지점이 \(sites.count)곳뿐이다 — \
                실행 경로·실패 경로·큐 축약·레인 귀속·사이드카 slug 가 모두 필요하다: \(sites)
                """)
    }

    /// 상태 봉투 스키마 열거의 모든 판본이 망라적 스위치에 등장한다.
    @Test func stateSchemaSwitchEnumeratesEveryVersion() throws {
        let text = try source("StateStore.swift")
        for schema in StateSchema.allCases {
            #expect(text.contains("case .v\(schema.rawValue)"),
                    "StateSchema.v\(schema.rawValue)가 망라적 스위치에 없다")
        }
        #expect(StateSchema.current == .v2, "봉투 스키마가 올라가지 않았다")
    }

    /// 감사 로그가 취하는 `flock`은 전부 비블로킹이다.
    ///
    /// 블로킹 `LOCK_EX` 한 줄이면 대기가 다시 무계가 되는데, 그 회귀는 **홀더가 살아서 멈춰 있을
    /// 때만** 드러난다 — 정상 경로에서는 배타 구역이 짧아 어떤 동작 테스트도 태우지 못하고, 죽은
    /// 홀더는 커널이 놓아 주므로 crash-exact 테스트도 태우지 못한다. 그래서 판정 대상이 텍스트다.
    ///
    /// 주석 줄은 제외한다 — 이 파일의 산문이 `flock`의 성질을 설명하므로, 제외하지 않으면 검사가
    /// 코드가 아니라 설명을 금지하게 된다.
    @Test func auditLogTakesNoBlockingFlock() throws {
        let offenders = try source("AuditLog.swift")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .enumerated()
            .filter { !$0.element.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .filter { $0.element.contains("flock(") && !$0.element.contains("LOCK_NB") && !$0.element.contains("LOCK_UN") }
            .map { "AuditLog.swift:\($0.offset + 1)" }
        #expect(offenders.isEmpty,
                "감사 로그에 블로킹 flock 이 있다 — 멈춘 홀더 앞에서 대기가 무계가 된다: \(offenders)")
    }

    /// 코디네이터 본문에 취소 전파형 대기가 남아 있지 않다.
    ///
    /// 데드라인 대기가 협력 타이머에서 오프풀 타이머로 옮겨졌으므로 그 잔재가 0이어야 한다.
    /// 하나라도 남으면 유기 계약("취소는 스텝을 끊지 않는다")이 컴파일 신호 없이 깨진다.
    @Test func coordinatorHasNoCancellationPropagatingSleep() throws {
        let text = try source("MutationCoordinator.swift")
        #expect(!text.contains("Task.sleep"), "코디네이터에 Task.sleep 잔재가 남아 있다")
    }

    /// 운영 조정자를 만드는 자리는 차용 조립 파일 하나다.
    ///
    /// 조정자를 다른 자리에서도 만들면 레인 잠금과 차용 배선이 그 자리마다 다시 맞춰져야 하고, 배선 없이 만든
    /// 조정자는 차용 의도를 모두 거부한 채 조용히 돈다. 주석 줄은 건너뛴다.
    @Test func coordinatorIsConstructedOnlyInBorrowAssembly() throws {
        let sources = packageRootDirectory().appendingPathComponent("Sources", isDirectory: true)
        let walker = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)
        var scanned = 0
        var sites: [String] = []
        while let url = walker?.nextObject() as? URL {
            guard url.pathExtension == "swift" else { continue }
            scanned += 1
            let text = try String(contentsOf: url, encoding: .utf8)
            for (number, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard !trimmed.hasPrefix("//"), line.contains("MutationCoordinator(") else { continue }
                sites.append("\(url.lastPathComponent):\(number + 1)")
            }
        }
        #expect(scanned >= 100, "소스를 찾지 못했다 — 경로 유도가 빗나갔다: \(sources.path)")
        #expect(!sites.isEmpty, "조정자 생성 지점을 찾지 못했다")
        #expect(sites.allSatisfy { $0.hasPrefix("BorrowAssembly.swift:") }, "조정자 생성 지점이 조립 파일 밖에 있다: \(sites)")
    }

    /// `token` 이 줄에 단어 경계로 나오는가. 앞 글자가 식별자 글자이면 다른 이름의 일부다 — `openLaneLock(` 은
    /// `LaneLock(` 이 아니다. 식별자 글자로 시작하지 않는 토큰(`.submit(`)은 그 자체가 경계다.
    static func occursOnWordBoundary(_ token: String, in line: Substring) -> Bool {
        guard let first = token.first, first.isLetter || first.isNumber || first == "_" else {
            return line.contains(token)
        }
        var rest = line[...]
        while let range = rest.range(of: token) {
            let preceding = range.lowerBound == line.startIndex ? nil : line[line.index(before: range.lowerBound)]
            if let preceding, preceding.isLetter || preceding.isNumber || preceding == "_" {
                rest = rest[range.upperBound...]
                continue
            }
            return true
        }
        return false
    }

    /// 디렉터리 아래 Swift 소스에서 `tokens` 가 단어 경계로 나오는 줄. 주석 줄은 건너뛴다.
    private func sites(of tokens: [String], under directory: URL,
                       excluding excluded: Set<String> = []) throws -> (scanned: Int, sites: [String]) {
        let walker = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil)
        var scanned = 0
        var sites: [String] = []
        while let url = walker?.nextObject() as? URL {
            guard url.pathExtension == "swift", !excluded.contains(url.lastPathComponent) else { continue }
            scanned += 1
            let text = try String(contentsOf: url, encoding: .utf8)
            for (number, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard !trimmed.hasPrefix("//"), !trimmed.hasPrefix("*"), !trimmed.hasPrefix("/*") else { continue }
                for token in tokens where Self.occursOnWordBoundary(token, in: line) {
                    sites.append("\(url.lastPathComponent):\(number + 1) \(token)")
                }
            }
        }
        return (scanned, sites)
    }

    /// 단어 경계 술어의 고정물 판정. 레인 잠금 생성 줄은 잡고, 이름에 그것을 품은 호출은 잡지 않는다.
    @Test func laneLockPredicateMatchesOnAWordBoundary() {
        #expect(Self.occursOnWordBoundary("LaneLock(", in: "let l = try LaneLock(vaultDirectory: v)"))
        #expect(Self.occursOnWordBoundary("LaneLock(", in: "LaneLock(vaultDirectory: v)"))
        #expect(!Self.occursOnWordBoundary("LaneLock(", in: "let l = try openLaneLock(vaultDirectory: v)"))
        #expect(!Self.occursOnWordBoundary("LaneLock(", in: "let p = BorrowLaneLockProbe(lock)"))
        #expect(Self.occursOnWordBoundary(".submit(", in: "await coordinator.submit(request)"))
    }

    /// 앱 소스는 레인 잠금을 열지 않고 조정자에 직접 제출하지 않는다 — 잠금과 조정자는 Kit 의 레인 핵심 하나가
    /// 만들고, 앱은 차용 컨트롤러와 런타임을 통해서만 변형한다.
    @Test func appSourcesOpenNoLaneLockAndSubmitNothing() throws {
        let app = packageRootDirectory().appendingPathComponent("Sources/CCLaneApp", isDirectory: true)
        let found = try sites(of: ["LaneLock(", ".submit("], under: app)
        #expect(found.scanned >= 10, "앱 소스를 찾지 못했다 — 경로 유도가 빗나갔다: \(app.path)")
        #expect(found.sites.isEmpty, "앱 소스가 레인 잠금을 열거나 직접 제출한다: \(found.sites)")
    }

    /// 대화형 재바인딩 정문과 디렉터리 변형 가드는 소스 어디서도 만들지 않는다 — 조정자를 거치지 않는
    /// 변형 경로가 다시 생기지 않게 한다. 정의 파일은 뺀다.
    @Test func rebindAndMutationGuardAreConstructedNowhere() throws {
        let sources = packageRootDirectory().appendingPathComponent("Sources", isDirectory: true)
        let found = try sites(of: ["InteractiveRebind(", "DirectoryMutationGuard("], under: sources,
                              excluding: ["InteractiveRebind.swift", "DirectoryMutationGuard.swift"])
        #expect(found.scanned >= 100, "소스를 찾지 못했다 — 경로 유도가 빗나갔다: \(sources.path)")
        #expect(found.sites.isEmpty, "정문 생성 지점이 있다: \(found.sites)")
    }
}
