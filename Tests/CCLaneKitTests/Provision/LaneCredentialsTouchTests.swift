import Darwin
import Foundation
import Testing
@testable import CCLaneKit

/// 갱신 결과를 정해 두고 받은 설정 디렉터리를 남기는 가짜. 경로별 시험이 실패를 주입할 때도 쓴다.
final class RecordingCredentialsTouch: LaneCredentialsTouching, @unchecked Sendable {
    private let lock = NSLock()
    private let result: LaneCredentialsTouchResult
    private var dirs: [String] = []

    init(_ result: LaneCredentialsTouchResult) { self.result = result }

    func touch(forConfigDir configDir: String) -> LaneCredentialsTouchResult {
        lock.lock(); defer { lock.unlock() }
        dirs.append(configDir)
        return result
    }

    var touchedDirectories: [String] { lock.lock(); defer { lock.unlock() }; return dirs }
}

/// 자격 파일 수정 시각 갱신의 운영 구현과 그 감사 기록. 운영 구현은 실제 임시 파일로 잰다.
@Suite(.offPool) struct LaneCredentialsTouchTests {
    private let trash = FixtureTrash()
    private static let past = Date(timeIntervalSince1970: 1_000_000_000)
    private static let content = Data(#"{"x":1}"#.utf8)

    private func directory() throws -> URL {
        let root = testTemporaryRoot.appendingPathComponent("cc-lane-touch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        trash.track(root)
        return root
    }

    private static func credentials(in dir: URL) -> URL { URL(fileURLWithPath: loginCredentialsPath(forConfigDir: dir.path)) }

    private static func modified(_ url: URL) throws -> Date {
        try #require(try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)
    }

    private static func permissions(_ url: URL) throws -> Int {
        try #require(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
    }

    /// 과거 시각의 자격 파일을 만든다.
    private static func plant(in dir: URL, mode: Int) throws -> URL {
        let file = credentials(in: dir)
        try content.write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: mode), .modificationDate: past],
                                              ofItemAtPath: file.path)
        return file
    }

    // MARK: - 운영 구현

    /// 있는 파일은 수정 시각만 바뀐다. 소유자 읽기 전용이어도 소유자는 시각을 올릴 수 있다.
    @Test(arguments: [0o600, 0o400])
    func presentFileIsTouchedWithoutChangingItsContent(mode: Int) throws {
        let dir = try directory()
        let file = try Self.plant(in: dir, mode: mode)

        #expect(LaneCredentialsUtimesTouch().touch(forConfigDir: dir.path) == .touched)
        #expect(try Self.modified(file) != Self.past)
        #expect(try Data(contentsOf: file) == Self.content)
        #expect(try Self.permissions(file) == mode)
    }

    /// 링크는 따라간다 — 떠 있는 CC 가 조회하는 것과 같은 파일의 시각이 오른다.
    @Test func symlinkIsFollowedToTheFile() throws {
        let dir = try directory()
        let target = dir.appendingPathComponent("real.json")
        try Self.content.write(to: target)
        try FileManager.default.setAttributes([.modificationDate: Self.past], ofItemAtPath: target.path)
        try FileManager.default.createSymbolicLink(atPath: Self.credentials(in: dir).path,
                                                   withDestinationPath: target.path)

        #expect(LaneCredentialsUtimesTouch().touch(forConfigDir: dir.path) == .touched)
        #expect(try Self.modified(target) != Self.past)
        #expect(try Data(contentsOf: target) == Self.content)
    }

    @Test func missingFileIsAbsentAndNotCreated() throws {
        let dir = try directory()
        #expect(LaneCredentialsUtimesTouch().touch(forConfigDir: dir.path) == .absent)
        #expect(!FileManager.default.fileExists(atPath: Self.credentials(in: dir).path))
    }

    /// 끊긴 링크는 양쪽 모두 없는 것으로 읽는다. 링크 대상도 생기지 않는다.
    @Test func brokenSymlinkIsAbsentAndItsTargetIsNotCreated() throws {
        let dir = try directory()
        let target = dir.appendingPathComponent("gone.json")
        try FileManager.default.createSymbolicLink(atPath: Self.credentials(in: dir).path,
                                                   withDestinationPath: target.path)

        #expect(LaneCredentialsUtimesTouch().touch(forConfigDir: dir.path) == .absent)
        #expect(!FileManager.default.fileExists(atPath: target.path))
    }

    /// 설정 디렉터리 자리에 파일이 있으면 그 아래 경로는 없는 것이다.
    @Test func pathBelowAFileIsAbsent() throws {
        let dir = try directory()
        let file = dir.appendingPathComponent("not-a-dir")
        try Self.content.write(to: file)

        #expect(LaneCredentialsUtimesTouch().touch(forConfigDir: file.path) == .absent)
        #expect(try Data(contentsOf: file) == Self.content)
    }

    @Test func selfReferencingSymlinkFailsWithELOOP() throws {
        let dir = try directory()
        let link = Self.credentials(in: dir).path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: link)

        #expect(LaneCredentialsUtimesTouch().touch(forConfigDir: dir.path) == .failed(errno: ELOOP))
    }

    @Test(arguments: [ENOENT, ENOTDIR])
    func pathAbsenceClassifiesAsAbsent(code: Int32) {
        #expect(LaneCredentialsUtimesTouch.classify(errno: code) == .absent)
    }

    @Test(arguments: [EACCES, EPERM, EROFS, ELOOP, EIO])
    func otherErrnosClassifyAsFailed(code: Int32) {
        #expect(LaneCredentialsUtimesTouch.classify(errno: code) == .failed(errno: code))
    }

    // MARK: - 신호와 기록

    @Test func eachResultLeavesItsEventAndFields() {
        let cases: [(LaneCredentialsTouchResult, LaneID, [String: AuditValue])] = [
            (.touched, .cc, ["lane": .string("cc"), "outcome": .string("touched"), "live_session_signal": .bool(true)]),
            (.absent, .cci, ["lane": .string("cci"), "outcome": .string("absent"), "live_session_signal": .bool(false)]),
            (.failed(errno: EACCES), .cc, ["lane": .string("cc"), "outcome": .string("failed"),
                                           "live_session_signal": .bool(false), "errno": .int(Int(EACCES))]),
        ]
        for (result, lane, fields) in cases {
            let audit = InMemoryAuditLog()
            let touching = RecordingCredentialsTouch(result)
            LaneCredentialsSignal(touching: touching, audit: audit, actor: .scheduler)
                .send(lane: lane, configDir: "/fixture/lane-\(lane.rawValue)")

            #expect(touching.touchedDirectories == ["/fixture/lane-\(lane.rawValue)"])
            #expect(audit.recorded() == [AuditEvent(event: "lane_credentials_touch", actor: .scheduler, fields: fields)],
                    "\(result)")
        }
    }

    /// 사용량 수집의 토큰 되쓰기 신호는 레인 대신 계정 id 를 싣는다. 받은 설정 디렉터리 하나만 건드린다.
    @Test func configDirSignalCarriesTheAccountInsteadOfALane() {
        let cases: [(LaneCredentialsTouchResult, [String: AuditValue])] = [
            (.touched, ["account": .string("a"), "outcome": .string("touched"), "live_session_signal": .bool(true)]),
            (.absent, ["account": .string("a"), "outcome": .string("absent"), "live_session_signal": .bool(false)]),
            (.failed(errno: EACCES), ["account": .string("a"), "outcome": .string("failed"),
                                      "live_session_signal": .bool(false), "errno": .int(Int(EACCES))]),
        ]
        for (result, fields) in cases {
            let audit = InMemoryAuditLog()
            let touching = RecordingCredentialsTouch(result)
            LaneCredentialsSignal(touching: touching, audit: audit, actor: .scheduler)
                .send(configDir: "/fixture/acct-a", accountID: "a")

            #expect(touching.touchedDirectories == ["/fixture/acct-a"])
            #expect(audit.recorded() == [AuditEvent(event: "lane_credentials_touch", actor: .scheduler, fields: fields)],
                    "\(result)")
        }
    }

    @Test func configDirSignalTouchesTheRealFile() throws {
        let dir = try directory()
        let file = try Self.plant(in: dir, mode: 0o600)
        let audit = InMemoryAuditLog()
        LaneCredentialsSignal(touching: LaneCredentialsUtimesTouch(), audit: audit, actor: .scheduler)
            .send(configDir: dir.path, accountID: "a")
        #expect(try Self.modified(file) != Self.past)
        #expect(try Data(contentsOf: file) == Self.content)
        let event = try #require(audit.recorded().first)
        #expect(Set(event.fields.keys) == ["account", "outcome", "live_session_signal"])
        LaneCredentialsSignal.disabled.send(configDir: dir.path, accountID: "a")
    }

    /// 행위자는 조립 지점이 정한 값 그대로다.
    @Test(arguments: [AuditActor.scheduler, .cli])
    func actorIsTheOneTheAssemblyFixed(actor: AuditActor) {
        let audit = InMemoryAuditLog()
        LaneCredentialsSignal(touching: RecordingCredentialsTouch(.touched), audit: audit, actor: actor)
            .send(lane: .cc, configDir: "/fixture/lane-cc")
        #expect(audit.recorded().map(\.actor) == [actor])
    }

    @Test func disabledSignalNeitherTouchesNorRecords() throws {
        let dir = try directory()
        let file = try Self.plant(in: dir, mode: 0o600)
        LaneCredentialsSignal.disabled.send(lane: .cc, configDir: dir.path)
        #expect(try Self.modified(file) == Self.past)
    }

    /// 실제 파일을 갱신한 기록에도 경로와 파일 내용이 들어가지 않는다.
    @Test func recordCarriesNoPathOrContent() throws {
        let dir = try directory()
        _ = try Self.plant(in: dir, mode: 0o600)
        let audit = InMemoryAuditLog()
        LaneCredentialsSignal(touching: LaneCredentialsUtimesTouch(), audit: audit, actor: .cli)
            .send(lane: .cc, configDir: dir.path)

        let event = try #require(audit.recorded().first)
        #expect(event.fields["outcome"] == .string("touched"))
        #expect(Set(event.fields.keys) == ["lane", "outcome", "live_session_signal"])
        let text = String(decoding: try JSONEncoder().encode(event.fields), as: UTF8.self)
        #expect(!text.contains(dir.path))
        #expect(!text.contains(".credentials.json"))
        #expect(!text.contains(#""x""#))
    }
}
