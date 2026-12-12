import Foundation
import Testing
@testable import CCLaneKit

/// 레인 라이브 슬롯을 쓰는 차용 경로마다, 쓰는 순간 레인 문서에 계정 이동 승인이 이미 있는지 잰다. 승인 쓰기
/// 실패는 교체를 막지 않고 기록만 남긴다. 레인 핵심의 시작 진입점은 런타임 없이 승인을 쓴다.
///
/// 준비 단계는 신호 없는 기전으로 돌리고, 잴 단계만 신호와 가로채는 키체인을 단 기전으로 돌린다.
@Suite(.offPool) struct AccountMoveApprovalPathTests {
    private let trash = FixtureTrash()

    private static let home = "login:uuid-home:"
    private static let donor = "login:uuid-donor:"
    private static let secondDonor = "login:uuid-donor2:"

    /// 레인 라이브 슬롯 쓰기 순간의 레인 문서를 남기는 키체인. 나머지는 감싼 키체인에 넘긴다.
    private final class DocumentObservingKeychain: KeychainStore, @unchecked Sendable {
        private let inner: any KeychainStore
        private let liveSlot: KeychainSlot
        private let documentURL: URL
        private let lock = NSLock()
        private var seen: [JSONObject?] = []

        init(_ inner: any KeychainStore, liveSlot: KeychainSlot, documentURL: URL) {
            self.inner = inner
            self.liveSlot = liveSlot
            self.documentURL = documentURL
        }

        /// 라이브 슬롯 쓰기마다 그 순간의 문서. 읽지 못했으면 `nil`.
        var documents: [JSONObject?] { lock.withLock { seen } }

        func write(_ blob: Data, to slot: KeychainSlot) async throws(KeychainError) {
            if slot == liveSlot {
                let document = try? LaneDocumentIO.read(documentURL)
                lock.withLock { seen.append(document) }
            }
            try await inner.write(blob, to: slot)
        }

        func read(_ slot: KeychainSlot) async throws(KeychainError) -> Data { try await inner.read(slot) }
        func entryExists(_ slot: KeychainSlot) async throws(KeychainError) -> Bool {
            try await inner.entryExists(slot)
        }
        func probeLockStatus(_ slot: KeychainSlot) async throws(KeychainError) -> KeychainLockStatus {
            try await inner.probeLockStatus(slot)
        }
        func containingKeychain(_ slot: KeychainSlot) async throws(KeychainError) -> KeychainRef {
            try await inner.containingKeychain(slot)
        }
    }

    private struct Rig {
        let audit = InMemoryAuditLog()
        let notices = AccountMoveNoticeSlot()
        let sink = RecordingNoticeSink()
        let signal: AccountMoveApprovalSignal
        let keychain: DocumentObservingKeychain

        init(_ fx: BorrowFixture, listing: Bool = true) {
            let store = fx.store
            signal = AccountMoveApprovalSignal(
                snapshots: { () throws(VaultError) in
                    guard listing else { throw .fileReadFailed(path: "accounts", message: "fixture") }
                    return try store.listSnapshots()
                },
                audit: audit, actor: .scheduler, home: AccountMoveHomeSlot(), notices: notices)
            keychain = DocumentObservingKeychain(fx.keychain, liveSlot: fx.liveSlot, documentURL: fx.documentURL)
            notices.install(sink)
        }

        func run(_ fx: BorrowFixture, _ intent: MutationIntent) async throws -> BorrowTransition {
            try await fx.run(intent, approvalSignal: signal, keychain: keychain)
        }

        /// 승인 쓰기 행의 (outcome, missing) 들.
        var approvalRows: [AuditEvent] {
            audit.recorded().filter { $0.event == AccountMoveApprovalSignal.approvalEvent }
        }
    }

    private static func approvals(_ document: JSONObject?) -> [String: JSONValue] {
        guard let document,
              case .present(.object(let object)) = document.get(AccountMoveApprovals.approvalsKey) else { return [:] }
        var result: [String: JSONValue] = [:]
        for key in object.keys {
            if case .present(let value) = object.get(key) { result[key] = value }
        }
        return result
    }

    private static func approves(_ document: JSONObject?, from: String, to: String) -> Bool {
        approvals(document)["\(from)>\(to)"] == .bool(true)
    }

    private static func row(_ outcome: String, pairs: Int, missing: Int? = nil) -> AuditEvent {
        var fields: [String: AuditValue] = ["lane": .string("cc"), "outcome": .string(outcome), "pairs": .int(pairs)]
        if let missing { fields["missing"] = .int(missing) }
        return AuditEvent(event: AccountMoveApprovalSignal.approvalEvent, actor: .scheduler, fields: fields)
    }

    // MARK: - 차용 기전의 라이브 슬롯 쓰기

    @Test func borrowStartApprovesBeforeTheLiveWrite() async throws {
        let fx = try BorrowFixture(trash: trash)
        let rig = Rig(fx)

        #expect(try await rig.run(fx, .borrow(lane: .cc, donor: fx.donor)).after == .borrowed(.settle))
        #expect(try await fx.access(fx.liveSlot) == "donor-acc")

        let seen = rig.keychain.documents
        #expect(seen.count == 1)
        #expect(Self.approves(seen.first ?? nil, from: Self.home, to: Self.donor))
        // 볼트의 세 계정(home·alt·기증자) 사이 여섯 순서쌍.
        #expect(rig.approvalRows == [Self.row("written", pairs: 6)])
        #expect(rig.sink.recorded().isEmpty)
    }

    /// 재결속이 계정 키를 옮긴 뒤에도 승인과 레인 목록은 문서에 남는다.
    @Test func approvalsSurviveTheDocumentRebind() async throws {
        let fx = try BorrowFixture(trash: trash)
        let rig = Rig(fx)
        _ = try await rig.run(fx, .borrow(lane: .cc, donor: fx.donor))

        let document = try fx.document()
        #expect(try fx.documentUuid() == "uuid-donor")
        let expected = AccountMoveApprovals.pairKeys(try fx.store.listSnapshots())
        #expect(expected.count == 6)
        for key in expected {
            #expect(Self.approvals(document)[key] == .bool(true), "\(key)")
        }
        guard case .present(.array(let lane)) = document.get(AccountMoveApprovals.laneKey) else {
            Issue.record("레인 목록이 없다")
            return
        }
        #expect(lane.count == expected.count)
    }

    @Test func manualReturnApprovesBeforeTheLiveWrite() async throws {
        let fx = try BorrowFixture(trash: trash)
        try await fx.borrow()
        let rig = Rig(fx)

        #expect(try await rig.run(fx, .unborrow(lane: .cc)).after == .returning(.settle))
        #expect(try await fx.access(fx.liveSlot) == "home-acc")
        let seen = rig.keychain.documents
        #expect(seen.count == 1)
        #expect(Self.approves(seen.first ?? nil, from: Self.donor, to: Self.home))
        #expect(rig.approvalRows == [Self.row("written", pairs: 6)])
    }

    /// 반환 중 레인 슬롯 쓰기가 실패해 `returning/reinject` 에 남은 기록을 정숙 뒤 진행이 이어 간다.
    @Test func recoveryReturnApprovesBeforeTheLiveWrite() async throws {
        let fx = try BorrowFixture(trash: trash)
        try await fx.borrow()
        await fx.keychain.failWrite(attempt: await fx.keychain.totalWriteAttempts + 2)
        await #expect(throws: BorrowMechanismError.self) { _ = try await fx.run(.unborrow(lane: .cc)) }
        #expect(fx.phase == .returning(.reinject))
        fx.clock.advance(BorrowRecovery.quietSeconds)
        let rig = Rig(fx)

        #expect(try await rig.run(fx, .reconcileBorrow(lane: .cc)).after == .returning(.settle))
        #expect(try await fx.access(fx.liveSlot) == "home-acc")
        let seen = rig.keychain.documents
        #expect(seen.count == 1)
        #expect(Self.approves(seen.first ?? nil, from: Self.donor, to: Self.home))
    }

    /// 기증자 교체는 반납과 다른 기증자로의 차용 두 변형이다. 두 번 모두 쓰기 순간에 그 이동의 승인이 있다.
    @Test func donorSwitchApprovesBothSwaps() async throws {
        let fx = try BorrowFixture(trash: trash, secondDonor: true)
        try await fx.borrow()
        let rig = Rig(fx)

        _ = try await rig.run(fx, .unborrow(lane: .cc))
        var rounds = 0
        while fx.phase != BorrowPhase.none, rounds < 4 {
            fx.clock.advance(BorrowRecovery.settleSeconds)
            _ = try await rig.run(fx, .reconcileBorrow(lane: .cc))
            rounds += 1
        }
        #expect(fx.phase == BorrowPhase.none)
        let switched = try await rig.run(fx, .borrow(lane: .cc, donor: fx.secondDonor))
        #expect(switched.after == .borrowed(.settle) && switched.donorID == "u2")

        let seen = rig.keychain.documents
        #expect(seen.count == 2)
        #expect(Self.approves(seen.first ?? nil, from: Self.donor, to: Self.home))
        #expect(Self.approves(seen.last ?? nil, from: Self.home, to: Self.secondDonor))
        // 반납 때 세 계정, 두 번째 차용 때 기증자 사본이 더해져 네 계정.
        #expect(rig.approvalRows == [Self.row("written", pairs: 6), Self.row("written", pairs: 12)])
    }

    // MARK: - 바뀔 것이 없는 쓰기

    private static func shareDonor(_ fx: BorrowFixture) -> BorrowDonor {
        BorrowDonor(id: "u1", configDir: fx.donorDirectory, triggerWindow: .fiveHour, homeWindows: .unknown,
                    share: true)
    }

    /// 공유 중 기증자 사본을 레인에 맞추는 쓰기는 계정이 바뀌지 않으므로 문서를 다시 쓰지 않는다.
    @Test func shareSyncLeavesTheDocumentUnchanged() async throws {
        let fx = try BorrowFixture(trash: trash)
        let rig = Rig(fx)
        _ = try await rig.run(fx, .borrow(lane: .cc, donor: Self.shareDonor(fx)))
        await fx.keychain.plant(Data(BorrowFixture.credential(
            access: "donor-acc-3", refresh: "donor-acc-3-ref", expiresAt: (BorrowFixture.epoch + 10_800) * 1000,
            extra: #","mcpOAuth":{"donor":"stays"}"#).utf8), in: fx.donorSlot)
        let before = try Data(contentsOf: fx.documentURL)

        let synced = try await rig.run(fx, .reconcileBorrow(lane: .cc))
        #expect(synced.shareSync == .donorToLane)
        #expect(rig.approvalRows == [Self.row("written", pairs: 6), Self.row("unchanged", pairs: 6)])
        #expect(try Data(contentsOf: fx.documentURL) == before)
    }

    // MARK: - 사라진 승인과 실패

    /// Claude Code 가 지운 승인은 다음 쓰기에서 다시 쓰고, 알림은 (사유, 레인)마다 한 번이다.
    @Test func droppedApprovalsAreRestoredAndNoticedOnce() async throws {
        let fx = try BorrowFixture(trash: trash)
        let rig = Rig(fx)
        _ = try await rig.run(fx, .borrow(lane: .cc, donor: fx.donor))

        for _ in 0..<2 {
            var document = try fx.document()
            document.remove(AccountMoveApprovals.approvalsKey)
            try LaneDocumentIO.write(document, to: fx.documentURL)
            #expect(rig.signal.ensure(lane: .cc, documentURL: fx.documentURL) == .restored)
        }
        #expect(rig.approvalRows == [Self.row("written", pairs: 6), Self.row("restored", pairs: 6, missing: 6),
                                     Self.row("restored", pairs: 6, missing: 6)])
        #expect(rig.sink.recorded() == [.accountMoveApprovalsDropped(lane: "cc")])
        #expect(Self.approves(try fx.document(), from: Self.home, to: Self.donor))
    }

    /// 볼트 목록을 읽지 못해도 교체는 끝나고, 실패 행이 쓰기마다 남고 알림은 한 번이다.
    @Test func vaultListingFailureDoesNotBlockTheSwap() async throws {
        let fx = try BorrowFixture(trash: trash)
        let rig = Rig(fx, listing: false)

        #expect(try await rig.run(fx, .borrow(lane: .cc, donor: fx.donor)).after == .borrowed(.settle))
        #expect(try await fx.access(fx.liveSlot) == "donor-acc")
        #expect(try await rig.run(fx, .unborrow(lane: .cc)).after == .returning(.settle))
        #expect(try await fx.access(fx.liveSlot) == "home-acc")

        #expect(rig.approvalRows == [Self.row("failed", pairs: 0), Self.row("failed", pairs: 0)])
        #expect(rig.sink.recorded() == [.accountMoveApprovalFailed(lane: "cc")])
        #expect(Self.approvals(try fx.document()).isEmpty)
    }

    /// 레인 문서를 풀지 못하면 쓰지 않고 실패 행을 남긴다. 문서가 없는 레인은 바꿀 것이 없다.
    @Test func unparsableOrAbsentDocument() throws {
        let fx = try BorrowFixture(trash: trash)
        let rig = Rig(fx)
        let garbage = fx.root.appendingPathComponent("garbage.json")
        try Data("{not json".utf8).write(to: garbage)

        #expect(rig.signal.ensure(lane: .cc, documentURL: garbage) == .failed)
        #expect(try Data(contentsOf: garbage) == Data("{not json".utf8))
        let absent = fx.root.appendingPathComponent("absent.json")
        #expect(rig.signal.ensure(lane: .cc, documentURL: absent) == .unchanged)
        #expect(!FileManager.default.fileExists(atPath: absent.path))
        #expect(rig.approvalRows == [Self.row("failed", pairs: 2), Self.row("unchanged", pairs: 2)])
        #expect(rig.sink.recorded() == [.accountMoveApprovalFailed(lane: "cc")])
    }

    /// 알림 자리가 비어 있는 동안은 기록만 남고, 채운 뒤 다시 일어나면 그때 한 번 알린다.
    @Test func emptyNoticeSlotRecordsOnly() throws {
        let fx = try BorrowFixture(trash: trash)
        let audit = InMemoryAuditLog()
        let notices = AccountMoveNoticeSlot()
        let signal = AccountMoveApprovalSignal(
            snapshots: { () throws(VaultError) in throw .fileReadFailed(path: "accounts", message: "fixture") },
            audit: audit, actor: .scheduler, home: AccountMoveHomeSlot(), notices: notices)

        #expect(signal.ensure(lane: .cc, documentURL: fx.documentURL) == .failed)
        #expect(!notices.isInstalled)
        let sink = RecordingNoticeSink()
        notices.install(sink)
        #expect(signal.ensure(lane: .cc, documentURL: fx.documentURL) == .failed)
        #expect(signal.ensure(lane: .cc, documentURL: fx.documentURL) == .failed)
        #expect(sink.recorded() == [.accountMoveApprovalFailed(lane: "cc")])
        #expect(audit.recorded().filter { $0.event == AccountMoveApprovalSignal.approvalEvent }.count == 3)
    }

    /// 계정 홈 자리가 비어 있으면 실행 파일을 찾지 않고 `unreadable` 행을 프로세스당 한 번 남긴다.
    @Test func emptyHomeRecordsUnreadableOnce() async throws {
        let audit = InMemoryAuditLog()
        let signal = AccountMoveApprovalSignal(
            snapshots: { () throws(VaultError) in [] }, audit: audit, actor: .cli, home: AccountMoveHomeSlot(),
            notices: nil)
        signal.requestContractCheck()
        signal.requestContractCheck()
        await OffPool.runNonThrowing { signal.waitForContractChecks() }
        #expect(audit.recorded() == [AuditEvent(
            event: AccountMoveApprovalSignal.contractEvent, actor: .cli,
            fields: AccountMoveApprovalSignal.contractFields(verdict: .unreadable, version: "unknown"))])
    }

    /// 깨진 계약은 실행 파일 열쇠마다 한 번 기록하고 알린다. 같은 파일을 다시 검사해도 행이 늘지 않는다.
    @Test func brokenContractIsRecordedAndNoticedOncePerBinary() async throws {
        let home = "/home/fixture"
        let binary = home + "/.local/bin/claude"
        var bytes = Data([0xcf, 0xfa, 0xed, 0xfe])
        bytes.append(Data("sessionOwnerHold approvedAccountMoves?.[x]".utf8))
        let fixed = bytes
        let probe = AccountMoveContractProbe(fileSystem: AccountMoveContractFileSystem(
            isExecutableFile: { $0 == binary }, resolve: { $0 },
            identity: { _ in .init(size: Int64(fixed.count), modified: 1) }, read: { _ in fixed }))
        let audit = InMemoryAuditLog()
        let slot = AccountMoveHomeSlot()
        slot.install(home)
        let notices = AccountMoveNoticeSlot()
        let sink = RecordingNoticeSink()
        notices.install(sink)
        let signal = AccountMoveApprovalSignal(
            snapshots: { () throws(VaultError) in [] }, audit: audit, actor: .scheduler, home: slot,
            notices: notices, probe: probe)

        signal.requestContractCheck()
        signal.requestContractCheck()
        await OffPool.runNonThrowing { signal.waitForContractChecks() }
        #expect(audit.recorded() == [AuditEvent(
            event: AccountMoveApprovalSignal.contractEvent, actor: .scheduler,
            fields: AccountMoveApprovalSignal.contractFields(verdict: .broken, version: "unknown"))])
        #expect(sink.recorded() == [.accountMoveContractBroken(version: "unknown")])
    }

    /// 판정할 수 없는 실행 파일은 `undetermined` 행을 한 번 남기고 알리지 않는다.
    @Test func undeterminedContractIsRecordedOnceWithoutNotice() async throws {
        let home = "/home/fixture"
        let binary = home + "/.local/bin/claude"
        var bytes = Data([0xcf, 0xfa, 0xed, 0xfe])
        bytes.append(Data("sessionOwnerHold approvedAccountMoves".utf8))
        let fixed = bytes
        let probe = AccountMoveContractProbe(fileSystem: AccountMoveContractFileSystem(
            isExecutableFile: { $0 == binary }, resolve: { $0 },
            identity: { _ in .init(size: Int64(fixed.count), modified: 1) }, read: { _ in fixed }))
        let audit = InMemoryAuditLog()
        let slot = AccountMoveHomeSlot()
        slot.install(home)
        let notices = AccountMoveNoticeSlot()
        let sink = RecordingNoticeSink()
        notices.install(sink)
        let signal = AccountMoveApprovalSignal(
            snapshots: { () throws(VaultError) in [] }, audit: audit, actor: .scheduler, home: slot,
            notices: notices, probe: probe)

        signal.requestContractCheck()
        signal.requestContractCheck()
        await OffPool.runNonThrowing { signal.waitForContractChecks() }
        #expect(audit.recorded() == [AuditEvent(
            event: AccountMoveApprovalSignal.contractEvent, actor: .scheduler,
            fields: ["verdict": .string("undetermined"), "version": .string("unknown")])])
        #expect(sink.recorded().isEmpty)
    }

    // MARK: - 레인 핵심의 시작 진입점

    private func core(_ fixture: RebindFixture, audit: InMemoryAuditLog) throws -> InteractiveLaneCore {
        let account = LoginKeychainAccount(environmentUser: nil, systemUserName: NSUserName()).name
        let slots = try InteractiveLaneCore.liveSlots(env: fixture.env, account: account)
        let keychain = InMemoryKeychain(seed: [
            try #require(slots[.cc]): Data(RebindFixture.liveBlob.utf8),
            try #require(slots[.cci]): Data(RebindFixture.liveBlob.utf8),
        ])
        let inventory = InventoryEnvironment(home: fixture.root.path,
                                             inventoryFile: fixture.root.appendingPathComponent("accounts.json"),
                                             leasesDirectory: fixture.root.appendingPathComponent("leases", isDirectory: true))
        let usage = UsageEnvironment(inventory: inventory, usageFile: fixture.root.appendingPathComponent("usage.json"),
                                     trackerPlist: fixture.root.appendingPathComponent("tracker.plist"))
        return try InteractiveLaneCore(env: fixture.env, usage: usage, audit: audit, keychain: keychain)
    }

    private static func coreRow(_ outcome: String, pairs: Int, missing: Int? = nil) -> AuditEvent {
        var fields: [String: AuditValue] = ["lane": .string("cc"), "outcome": .string(outcome), "pairs": .int(pairs)]
        if let missing { fields["missing"] = .int(missing) }
        return AuditEvent(event: AccountMoveApprovalSignal.approvalEvent, actor: .scheduler, fields: fields)
    }

    /// 런타임 없이 핵심만으로 승인을 쓰고, 빈 홈의 계약 검사는 `unreadable` 행 하나다. `cci` 는 승인 레인이 아니다.
    @Test func coreStartWritesApprovalsWithoutARuntime() async throws {
        let fixture = try RebindFixture(trash: trash, cci: true)
        let audit = InMemoryAuditLog()
        let core = try core(fixture, audit: audit)
        let cciBefore = try Data(contentsOf: fixture.laneDirectory(.cci).appendingPathComponent(".claude.json"))

        core.startAccountMoveApprovals(home: "")
        await OffPool.runNonThrowing { core.approvalSignal.waitForContractChecks() }

        #expect(Self.approves(try LaneDocumentIO.read(fixture.documentURL), from: "login:uuid-a:", to: "login:uuid-b:"))
        #expect(Self.approves(try LaneDocumentIO.read(fixture.documentURL), from: "login:uuid-b:", to: "login:uuid-a:"))
        #expect(try Data(contentsOf: fixture.laneDirectory(.cci).appendingPathComponent(".claude.json")) == cciBefore)
        #expect(audit.recorded() == [
            Self.coreRow("written", pairs: 2),
            AuditEvent(event: AccountMoveApprovalSignal.contractEvent, actor: .scheduler,
                       fields: AccountMoveApprovalSignal.contractFields(verdict: .unreadable, version: "unknown")),
        ])
    }

    /// 다른 쪽이 레인 잠금을 쥐고 있으면 승인을 쓰지 않고 행도 남기지 않는다.
    @Test func coreStartSkipsAHeldLane() async throws {
        let fixture = try RebindFixture(trash: trash, cci: true)
        let audit = InMemoryAuditLog()
        let core = try core(fixture, audit: audit)
        let holder = try LaneLock(vaultDirectory: fixture.env.vaultRoot)
        let acquired = try await OffPool.run { try holder.acquireExclusive(within: .seconds(1)) }
        #expect(acquired == .acquired)
        defer { try? holder.release() }
        let before = try Data(contentsOf: fixture.documentURL)

        core.startAccountMoveApprovals(home: "")
        await OffPool.runNonThrowing { core.approvalSignal.waitForContractChecks() }

        #expect(try Data(contentsOf: fixture.documentURL) == before)
        #expect(audit.recorded().filter { $0.event == AccountMoveApprovalSignal.approvalEvent }.isEmpty)
    }

    /// 알림 자리를 채우기 전의 실패는 기록만, 채운 뒤의 사라짐은 (사유, 레인)마다 한 번 알린다.
    @Test func coreNoticesFollowTheInstalledSink() throws {
        let fixture = try RebindFixture(trash: trash, cci: true)
        let audit = InMemoryAuditLog()
        let core = try core(fixture, audit: audit)
        core.startAccountMoveApprovals(home: "")

        let sink = RecordingNoticeSink()
        core.installAccountMoveNotices(sink)
        for _ in 0..<2 {
            var document = try LaneDocumentIO.read(fixture.documentURL)
            document.remove(AccountMoveApprovals.approvalsKey)
            try LaneDocumentIO.write(document, to: fixture.documentURL)
            core.startAccountMoveApprovals(home: "")
        }
        #expect(sink.recorded() == [.accountMoveApprovalsDropped(lane: "cc")])
        #expect(audit.recorded().filter { $0.event == AccountMoveApprovalSignal.approvalEvent } == [
            Self.coreRow("written", pairs: 2), Self.coreRow("restored", pairs: 2, missing: 2),
            Self.coreRow("restored", pairs: 2, missing: 2),
        ])
        // 빈 홈 행은 시작을 몇 번 불러도 하나다.
        #expect(audit.recorded().filter { $0.event == AccountMoveApprovalSignal.contractEvent }.count == 1)
    }
}
