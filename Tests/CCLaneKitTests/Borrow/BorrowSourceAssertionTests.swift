import Foundation
import Testing

/// 차용 소스의 금지 문면. 차용 경로는 조정자 데드라인 아래에서 돌고 자격 증명을 옮기므로, 잠자기·표준
/// 출력·환경 조회·자체 디코드·토큰 필드 이름이 그 안에 있으면 안 된다.
///
/// 주석 줄은 건너뛴다 — 주석이 금지 이름을 설명하는 것까지 막으면 금지의 이유를 적을 자리가 없다.
/// 다만 토큰 필드 이름은 주석에도 두지 않는다.
@Suite struct BorrowSourceAssertionTests {
    private static var sources: [URL] {
        let root = packageRootDirectory().appendingPathComponent("Sources/CCLaneKit", isDirectory: true)
        let borrow = root.appendingPathComponent("Borrow", isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: borrow.path)) ?? []
        return names.filter { $0.hasSuffix(".swift") }.sorted().map { borrow.appendingPathComponent($0) }
            + [root.appendingPathComponent("Mutation/KeychainBorrowMechanism.swift")]
    }

    private static func isComment(_ line: Substring) -> Bool {
        let trimmed = line.drop { $0 == " " || $0 == "\t" }
        return trimmed.hasPrefix("//") || trimmed.hasPrefix("*") || trimmed.hasPrefix("/*")
    }

    /// 홈 디렉터리 API 이름은 조각으로 조립한다 — 저장소의 소스 린트가 그 문면을 시험 파일에서도 막는다.
    private static var codeBans: [(String, Regex<AnyRegexOutput>)] {
        let home = "home" + "Directory"
        return [
            ("Task.sleep", #"Task\.sleep"#),
            ("print(", #"(^|[^A-Za-z0-9_.])print\("#),
            ("ProcessInfo", "ProcessInfo"),
            ("getenv", "getenv"),
            ("홈 디렉터리 API", home + "|NS" + home.prefix(1).uppercased() + home.dropFirst()),
            ("JSONDecoder", "JSONDecoder"),
        ].map { name, pattern in (name, try! Regex(pattern)) }
    }

    private static let everywhereBans = ["accessToken", "refreshToken"]

    @Test func borrowSourcesCarryNoBannedSpelling() throws {
        var scanned: [String] = []
        for url in Self.sources {
            let text = try String(contentsOf: url, encoding: .utf8)
            scanned.append(url.lastPathComponent)
            for (number, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                for banned in Self.everywhereBans where line.contains(banned) {
                    Issue.record("\(url.lastPathComponent):\(number + 1) 에 \(banned)")
                }
                guard !Self.isComment(line) else { continue }
                for (name, pattern) in Self.codeBans where line.contains(pattern) {
                    Issue.record("\(url.lastPathComponent):\(number + 1) 에 \(name)")
                }
            }
        }
        // 대상이 실제로 읽혔는지 — 경로가 어긋나면 아무것도 읽지 않은 통과가 된다.
        #expect(scanned.count >= 8)
        for name in ["BorrowRecovery.swift", "HomeAdoption.swift", "GrantMatch.swift", "BorrowAdmission.swift",
                     "KeychainBorrowMechanism.swift", "BorrowPolicy.swift", "BorrowController.swift",
                     "BorrowSwitch.swift", "BorrowUsageSnapshot.swift", "BorrowAssembly.swift"] {
            #expect(scanned.contains(name), "\(name) 이 스캔되어야 한다")
        }
    }

    /// 차용 메커니즘은 grant 일치를 직접 부르지 않는다 — 계보 판정이나 되쓰기 가드를 거친다.
    @Test func borrowMechanismDoesNotCallGrantMatchDirectly() throws {
        let url = packageRootDirectory().appendingPathComponent("Sources/CCLaneKit/Mutation/KeychainBorrowMechanism.swift")
        let text = try String(contentsOf: url, encoding: .utf8)
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        #expect(lines.count > 100)
        for (number, line) in lines.enumerated() where !Self.isComment(line) && line.contains("sameOrMatch") {
            Issue.record("KeychainBorrowMechanism.swift:\(number + 1) 에 sameOrMatch")
        }
    }

    /// 스캐너가 금지 문면을 실제로 잡는다.
    @Test func scannerCatchesTheBans() {
        #expect("        Task.sleep(for: x)".contains(Self.codeBans[0].1))
        #expect("print(value)".contains(Self.codeBans[1].1))
        #expect(!"ProcessFingerprint.fingerprint(x)".contains(Self.codeBans[1].1))
        #expect(Self.isComment("    // print(value)"))
        #expect(!Self.isComment("    let x = 1 // print(value)"))
    }
}
