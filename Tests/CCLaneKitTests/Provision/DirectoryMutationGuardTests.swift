import Testing
import Foundation
@testable import CCLaneKit

/// 프로세스 관측의 가짜. 살아 있는 pid 집합과 pid 별 시작 시각을 시험이 정한다.
struct FakeProcessProbe: ProcessProbing {
    var alive: Set<pid_t> = []
    var starts: [pid_t: Int64] = [:]
    func isAlive(_ pid: pid_t) -> Bool { alive.contains(pid) }
    func startEpochSecond(of pid: pid_t) -> Int64? { starts[pid] }
}

/// 임대 표 판독과 디렉터리 변형 가드. 임대 표는 임시 디렉터리 픽스처다.
@Suite struct DirectoryMutationGuardTests {
    private let trash = FixtureTrash()
    private static let fingerprint = "Fri Sep  4 00:35:25 2026"

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cc-lane-lease-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return trash.track(root)
    }

    private func makeLeases(_ root: URL) throws -> URL {
        let leases = root.appendingPathComponent("leases", isDirectory: true)
        try FileManager.default.createDirectory(at: leases, withIntermediateDirectories: true)
        return leases
    }

    private func writeLease(_ leases: URL, lineage: String, configDir: String,
                            pid: Int? = nil, fingerprint: String? = nil) throws {
        var fields = ["\"config_dir\": \"\(configDir)\""]
        if let pid { fields.append("\"owner_pid\": \(pid)") }
        if let fingerprint { fields.append("\"owner_fingerprint\": \"\(fingerprint)\"") }
        try Data("{\(fields.joined(separator: ", "))}\n".utf8)
            .write(to: leases.appendingPathComponent("\(lineage).json"))
    }

    private func recorded() throws -> Int64 {
        try #require(ProcessFingerprint.wallClockSeconds(Self.fingerprint))
    }

    // MARK: - 거절

    @Test func liveLeaseRefusesEveryVerb() throws {
        let root = try makeRoot()
        let leases = try makeLeases(root)
        let target = root.appendingPathComponent(".claude-work", isDirectory: true)
        // 기록자가 KST(+9) 에서 지문을 찍었다 — 실제 시작 시각과의 차이가 시간대 오프셋 꼴이다.
        let actual = try recorded() - 9 * 3600
        try writeLease(leases, lineage: "run-1-S2", configDir: target.path, pid: 501, fingerprint: Self.fingerprint)
        let guardian = DirectoryMutationGuard(reader: LeaseTableReader(leasesDirectory: leases),
                                              probe: FakeProcessProbe(alive: [501], starts: [501: actual]))
        for verb in DirectoryMutationVerb.allCases {
            #expect(guardian.admit(verb, directory: target) == .refusedLiveLease(lineage: "run-1-S2"), "\(verb)")
        }
    }

    @Test func leaseWithoutPidOrWithUnparsableFingerprintCountsAsLive() throws {
        let root = try makeRoot()
        let leases = try makeLeases(root)
        let noPid = root.appendingPathComponent(".claude-a").path
        let badPrint = root.appendingPathComponent(".claude-b").path
        try writeLease(leases, lineage: "no-pid", configDir: noPid)
        try writeLease(leases, lineage: "bad-print", configDir: badPrint, pid: 777, fingerprint: "yesterday-ish")
        let guardian = DirectoryMutationGuard(reader: LeaseTableReader(leasesDirectory: leases),
                                              probe: FakeProcessProbe(alive: [777], starts: [777: 1]))
        #expect(guardian.admit(.rebind, directory: URL(fileURLWithPath: noPid)) == .refusedLiveLease(lineage: "no-pid"))
        #expect(guardian.admit(.rebind, directory: URL(fileURLWithPath: badPrint)) == .refusedLiveLease(lineage: "bad-print"))
    }

    @Test func verbatimMismatchButSameDirectoryRefuses() throws {
        let root = try makeRoot()
        let leases = try makeLeases(root)
        let target = root.appendingPathComponent(".claude-work", isDirectory: true)
        try writeLease(leases, lineage: "slash", configDir: target.path + "/")
        try writeLease(leases, lineage: "dotdot",
                       configDir: root.path + "/sub/../.claude-other")
        let guardian = DirectoryMutationGuard(reader: LeaseTableReader(leasesDirectory: leases),
                                              probe: FakeProcessProbe())
        #expect(guardian.admit(.rebind, directory: target) == .refusedLiveLease(lineage: "slash"))
        #expect(guardian.admit(.retire, directory: root.appendingPathComponent(".claude-other"))
                == .refusedLiveLease(lineage: "dotdot"))
    }

    @Test func unparsableLeaseRefusesEveryDirectory() throws {
        let root = try makeRoot()
        let leases = try makeLeases(root)
        try Data("{not json".utf8).write(to: leases.appendingPathComponent("broken.json"))
        let guardian = DirectoryMutationGuard(reader: LeaseTableReader(leasesDirectory: leases),
                                              probe: FakeProcessProbe())
        let unrelated = root.appendingPathComponent(".claude-unrelated")
        guard case .refusedUndecidable(.unparsableEntry) = guardian.admit(.drain, directory: unrelated) else {
            Issue.record("해석할 수 없는 임대 파일이 판정 불가로 이어지지 않았다")
            return
        }
    }

    @Test func leaseMissingConfigDirOrWithRelativePathIsUndecidable() throws {
        for body in ["{\"owner_pid\": 1}", "{\"config_dir\": \".claude-work\"}", "{\"config_dir\": 3}", "[]"] {
            let root = try makeRoot()
            let leases = try makeLeases(root)
            try Data(body.utf8).write(to: leases.appendingPathComponent("x.json"))
            guard case .undecidable = LeaseTableReader(leasesDirectory: leases).read() else {
                Issue.record("판정 불가여야 한다: \(body)")
                continue
            }
        }
    }

    @Test func leasesPathThatIsAFileIsUndecidable() throws {
        let root = try makeRoot()
        let leases = root.appendingPathComponent("leases")
        try Data().write(to: leases)
        #expect(LeaseTableReader(leasesDirectory: leases).read() == .undecidable(.notADirectory(path: leases.path)))
    }

    // MARK: - 허용

    @Test func missingTableAllows() throws {
        let root = try makeRoot()
        let guardian = DirectoryMutationGuard(
            reader: LeaseTableReader(leasesDirectory: root.appendingPathComponent("absent")),
            probe: FakeProcessProbe())
        #expect(guardian.admit(.rebind, directory: root.appendingPathComponent(".claude-work")) == .allow)
    }

    @Test func deadOwnerAllows() throws {
        let root = try makeRoot()
        let leases = try makeLeases(root)
        let target = root.appendingPathComponent(".claude-work")
        try writeLease(leases, lineage: "gone", configDir: target.path, pid: 4321, fingerprint: Self.fingerprint)
        let guardian = DirectoryMutationGuard(reader: LeaseTableReader(leasesDirectory: leases),
                                              probe: FakeProcessProbe(alive: []))
        #expect(guardian.admit(.rebind, directory: target) == .allow)
    }

    @Test func reusedPidAllows() throws {
        let root = try makeRoot()
        let leases = try makeLeases(root)
        let target = root.appendingPathComponent(".claude-work")
        // 같은 pid 가 살아 있지만 시작 시각이 시간대 오프셋으로 설명되지 않게 다르다.
        let actual = try recorded() - 9 * 3600 + 7
        try writeLease(leases, lineage: "reused", configDir: target.path, pid: 900, fingerprint: Self.fingerprint)
        let guardian = DirectoryMutationGuard(reader: LeaseTableReader(leasesDirectory: leases),
                                              probe: FakeProcessProbe(alive: [900], starts: [900: actual]))
        #expect(guardian.admit(.rebind, directory: target) == .allow)
    }

    @Test func lockDirectoriesAndDotFilesAreNotLeases() throws {
        let root = try makeRoot()
        let leases = try makeLeases(root)
        let target = root.appendingPathComponent(".claude-work")
        try FileManager.default.createDirectory(at: leases.appendingPathComponent("run-1-S2.lock"),
                                                withIntermediateDirectories: false)
        try Data("{partial".utf8).write(to: leases.appendingPathComponent(".run-1-S2.json.tmp"))
        let guardian = DirectoryMutationGuard(reader: LeaseTableReader(leasesDirectory: leases),
                                              probe: FakeProcessProbe())
        #expect(LeaseTableReader(leasesDirectory: leases).read() == .table([]))
        #expect(guardian.admit(.rebind, directory: target) == .allow)
    }

    @Test func liveLeaseOnAnotherDirectoryAllows() throws {
        let root = try makeRoot()
        let leases = try makeLeases(root)
        try writeLease(leases, lineage: "other", configDir: root.appendingPathComponent(".claude-other").path)
        let guardian = DirectoryMutationGuard(reader: LeaseTableReader(leasesDirectory: leases),
                                              probe: FakeProcessProbe())
        #expect(guardian.admit(.rebind, directory: root.appendingPathComponent(".claude-work")) == .allow)
    }

    // MARK: - 운영 탐침

    /// 운영 탐침과 지문 판독을 이 프로세스 자신으로 맞물려 본다 — 기록자가 찍는 모양(지역 시각)의
    /// 지문이 살아 있는 소유자로 읽혀야 한다.
    @Test func systemProbeRecognisesThisProcessFromALocalTimeFingerprint() throws {
        let probe = SystemProcessProbe()
        let pid = ProcessInfo.processInfo.processIdentifier
        #expect(probe.isAlive(pid))
        let start = try #require(probe.startEpochSecond(of: pid))
        #expect(Double(start) <= Date().timeIntervalSince1970)

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "EEE MMM d HH:mm:ss yyyy"
        let fingerprint = formatter.string(from: Date(timeIntervalSince1970: TimeInterval(start)))
        let lease = LeaseRecord(lineage: "self", configDir: "/x", ownerPid: pid, ownerFingerprint: fingerprint)
        #expect(LeaseLiveness.isLive(lease, probe: probe))
    }

    @Test func systemProbeNeverTreatsNonPositivePidAsAlive() {
        let probe = SystemProcessProbe()
        #expect(!probe.isAlive(0))
        #expect(!probe.isAlive(-1))
        #expect(probe.startEpochSecond(of: 0) == nil)
    }
}
