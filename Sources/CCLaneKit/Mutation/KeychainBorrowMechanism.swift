import Foundation

/// 차용 메커니즘의 타입 없는 실패. 첫 키체인 쓰기 뒤의 실패는 모두 이것으로 나간다. 자격 증명 바이트를
/// 싣지 않는다 — 슬롯과 경로만 싣는다.
enum BorrowMechanismError: Error, Equatable, Sendable {
    case unsupportedIntent
    case rebind(RebindMechanismError)
    case vault(VaultError)
    case keychain(KeychainError)
    case recordWriteFailed
    case recordUnreadable
    /// 차용 중인 기록에 기증자나 홈이 없다.
    case recordIncomplete
    case credentialNotAnObject(slot: KeychainSlot)
    /// 기증자 슬롯에 옮길 grant 가 없다.
    case donorCredentialUnusable(slot: KeychainSlot)
    /// 기증자 슬롯을 비우기 전 재판독이 주입한 사본과 어긋났다.
    case injectionRecheckMismatch
    case verifyMismatch(String)
}

/// 레인 cc 의 차용·반환·진행. 조정자가 레인 락 안에서 부른다.
///
/// 차용은 한 변형 안에서 `intent/admit` → `park` → `inject` → `empty` → `borrowed/settle` 로 간다. 각
/// 단계의 이름은 그 단계의 첫 키체인 쓰기 직전에 기록에 다시 쓴다 — 크래시 뒤 진행이 기록을 일지로 삼아
/// 어디까지 갔는지를 슬롯과 함께 판정한다. 공유 기증자의 차용은 `inject` 뒤 `empty` 를 건너뛰고 기증자 슬롯을
/// 그대로 둔 채 `borrowed/shared` 로 서며, 그 뒤의 공유 점검이 두 사본을 맞추거나 옮김으로 전환한다.
///
/// 첫 키체인 쓰기(홈 사본 파킹) 전에는 타입 있는 거부만, 그 뒤에는 타입 없는 오류만 던진다. 조정자는
/// 차용의 타입 없는 오류를 같은 변형 안의 자동 롤백으로 보내고, 롤백은 기록의 단계로 중단 표를 돈다.
///
/// 토큰 값은 블롭 그대로 슬롯 사이를 옮길 뿐 해석하지 않는다. 만료 확인과 같은 grant 비교만 로그인
/// 투영의 가린 형으로 한다.
final class KeychainBorrowMechanism: MutationMechanism {
    private let env: EngineEnv
    private let keychain: any KeychainStore
    private let liveSlots: [LaneID: KeychainSlot]
    private let slotOfDonor: @Sendable (String) -> KeychainSlot
    private let records: any BorrowRecordStoring
    private let admission: BorrowAdmission
    private let usageFile: URL
    private let inventory: @Sendable () -> [InventoryAccount]
    private let identity: @Sendable (String) -> OrgHash?
    private let publisher: any BorrowPublishing
    private let now: @Sendable () -> Int64
    private let nonce: @Sendable () -> String
    private let census: any BorrowCensusSource
    private let credentialsSignal: LaneCredentialsSignal

    /// - Parameters:
    ///   - liveSlots: 레인별 라이브 자격 증명 슬롯. 조립 지점이 계산해 넘긴다.
    ///   - donorSlot: 기증자 설정 디렉터리(축자)에서 그 자격 증명 슬롯을 계산한다. 조립 지점이 넘긴다.
    ///   - now: 벽시계 epoch 초.
    ///   - census: 공유 점검이 기증자 디렉터리를 다시 재는 센서스. 늘 판정불가면 공유는 옮김으로 전환하지 않는다.
    ///   - credentialsSignal: 라이브 슬롯 쓰기가 성공할 때마다 레인 자격 파일의 수정 시각을 올리고 기록한다.
    init(env: EngineEnv, keychain: any KeychainStore, liveSlots: [LaneID: KeychainSlot],
         donorSlot: @escaping @Sendable (String) -> KeychainSlot, records: any BorrowRecordStoring,
         leases: RouterLeaseTable, usageFile: URL, inventory: @escaping @Sendable () -> [InventoryAccount],
         identity: @escaping @Sendable (String) -> OrgHash? = { AccountIdentity.read(configDir: $0).orgHash },
         publisher: any BorrowPublishing, now: @escaping @Sendable () -> Int64,
         nonce: @escaping @Sendable () -> String,
         census: any BorrowCensusSource = UndeterminableBorrowCensus(),
         credentialsSignal: LaneCredentialsSignal = .disabled) {
        self.env = env
        self.keychain = keychain
        self.liveSlots = liveSlots
        self.slotOfDonor = donorSlot
        self.records = records
        self.admission = BorrowAdmission(store: records, leases: leases, usageFile: usageFile, now: now,
                                         nonce: nonce, identity: identity)
        self.usageFile = usageFile
        self.inventory = inventory
        self.identity = identity
        self.publisher = publisher
        self.now = now
        self.nonce = nonce
        self.census = census
        self.credentialsSignal = credentialsSignal
    }

    private var store: AccountSnapshotStore { AccountSnapshotStore(layout: env.vault) }
    private var adoption: HomeAdoption { HomeAdoption(layout: env.vault) }

    // MARK: - MutationMechanism

    /// 리바인드 계열의 CAS 이음매라 차용은 쓰지 않는다.
    func observe(_ lane: LaneID) throws -> LaneObservation {
        throw BorrowMechanismError.unsupportedIntent
    }

    func apply(_ intent: MutationIntent, spawn: BoundChildSpawner) async throws -> MutationApplyResult {
        switch intent {
        case .borrow(let lane, let donor):
            return .borrowTransitioned(try await borrow(lane, donor: donor))
        case .unborrow(let lane):
            return .borrowTransitioned(try await unborrow(lane))
        case .reconcileBorrow(let lane):
            return .borrowTransitioned(try await reconcile(lane))
        case .rebind, .rollback, .refresh, .migrate:
            throw BorrowMechanismError.unsupportedIntent
        }
    }

    /// 같은 변형 안의 자동 롤백. 기록을 일지로 삼아 중단 표를 돈다 — 같은 프로세스가 띄운 자식은 이미
    /// 거둬졌으므로 정숙 판정을 하지 않는다.
    func rollback(_ lane: LaneID, spawn: BoundChildSpawner) async throws -> RollbackEffect {
        let target = try laneTarget(lane)
        switch records.read() {
        case .corrupt:
            throw BorrowMechanismError.recordUnreadable
        case .absent:
            break
        case .valid(let record):
            if case .intent(let stage) = record.phase {
                _ = try await runAbort(record, stage: stage, target: target)
            }
        }
        return RollbackEffect(restoredGeneration: Int(try generation(target)))
    }

    /// 파일만 본다.
    func verify(_ intent: MutationIntent, spawn: BoundChildSpawner) async throws {
        switch intent {
        case .borrow(let lane, _):
            let record = try heldRecord()
            guard record.phase == .borrowed(.settle) || record.phase == .borrowed(.shared) else {
                throw BorrowMechanismError.verifyMismatch("차용 뒤 기록이 정착 단계나 공유 단계가 아니다")
            }
            try verifyBinding(lane, slug: try donorSlug(record))
        case .unborrow(let lane):
            let record = try heldRecord()
            if record.phase == .returning(.settle) {
                try verifyBinding(lane, slug: try homeSlug(record))
            }
        case .reconcileBorrow:
            if case .corrupt = records.read() { throw BorrowMechanismError.recordUnreadable }
        case .rebind, .rollback, .refresh, .migrate:
            throw BorrowMechanismError.unsupportedIntent
        }
    }

    // MARK: - 차용

    private func borrow(_ lane: LaneID, donor: BorrowDonor) async throws -> BorrowTransition {
        // 첫 키체인 쓰기 전 — 타입 있는 거부만 던진다.
        guard let target = try? laneTarget(lane),
              let pool = try? store.loadPool(),
              let bound = pool.bindings.first(where: { $0.lane == lane.rawValue }),
              pool.accounts.contains(where: { $0.slug == bound.slug }),
              let home = AccountSlug(bound.slug)
        else { throw MutationFault.borrowRefused(.laneUnbound) }
        // 기증자 id 는 볼트 사본 이름과 풀 바인딩 슬러그가 된다. 풀 계정과 겹치면 그 계정의 사본을 덮고,
        // 고아 차용 바인딩을 풀 계정 바인딩과 가를 수 없게 된다.
        guard let donorSlug = AccountSlug(donor.id), donorSlug != home,
              !pool.accounts.contains(where: { $0.slug == donor.id }),
              donor.configDir != target.configDir
        else { throw MutationFault.borrowRefused(.donorIneligible) }
        let donorSlot = slotOfDonor(donor.configDir)
        let parking = VaultSlotNaming.accountSlot(slug: home, account: target.liveSlot.account)
        for slot in [target.liveSlot, donorSlot, parking] {
            guard (try? await keychain.entryExists(slot)) == true else {
                throw MutationFault.borrowRefused(.keychainAccessDenied)
            }
        }

        // intent/admit.
        var record: BorrowRecord
        let dwellBasis: Int64
        switch admission.admit(laneConfigDir: target.configDir, home: home.rawValue, donor: donor,
                               inventory: inventory()) {
        case .failure(let refusal): throw MutationFault.borrowRefused(refusal)
        case .success(let admitted):
            record = admitted.record
            dwellBasis = admitted.dwellBasis
        }

        // intent/park — 읽기와 확인은 아직 쓰기 전이다. 거부하면 기록을 직전 체류 기준의 `none` 으로 철회한다.
        let ccBlob: Data
        do { ccBlob = try await keychain.read(target.liveSlot) } catch {
            throw withdraw(record, .keychainAccessDenied, dwellBasis: dwellBasis)
        }
        guard case .live(let credential) = LoginCredentialProjection.project(ccBlob),
              credential.expiresAt >= (now() + BorrowRecovery.outgoingMarginSeconds) * 1000
        else { throw withdraw(record, .outgoingTokenExpiring, dwellBasis: dwellBasis) }
        guard case .object(let ccObject)? = try? CanonJSON.parse(ccBlob) else {
            throw withdraw(record, .keychainAccessDenied, dwellBasis: dwellBasis)
        }
        guard let donorDocument = try? LaneDocumentIO.read(Self.documentFile(donor.configDir)) else {
            throw withdraw(record, .donorIneligible, dwellBasis: dwellBasis)
        }
        guard let laneDocument = try? LaneDocumentIO.read(target.documentURL) else {
            throw withdraw(record, .laneUnbound, dwellBasis: dwellBasis)
        }
        // 반환의 되쓰기 가드가 요구하는 계정 구별을 여기서 먼저 요구한다 — 통과하지 못하는 쌍은 차용할 수는
        // 있어도 반환할 수 없다. 볼트 사본은 아래에서 이 두 문서로 뜨므로 가드가 볼 홈·기증자 uuid 가 이 값이다.
        let laneAccount = LaneDocumentIO.accountUuid(of: laneDocument)
        guard !laneAccount.isEmpty else { throw withdraw(record, .laneUnbound, dwellBasis: dwellBasis) }
        let donorAccount = LaneDocumentIO.accountUuid(of: donorDocument)
        guard !donorAccount.isEmpty, donorAccount != laneAccount else {
            throw withdraw(record, .donorIneligible, dwellBasis: dwellBasis)
        }
        // 공유는 기증자 슬롯을 비우지 않으므로 두 사본이 함께 산다 — 기증자 grant 가 공유 시작 여유를 넘게
        // 남았을 때만 서야, 공유가 레인 CLI 의 갱신 창에 닿기 전에 끝난다.
        if record.share {
            let donorBlob: Data
            do { donorBlob = try await keychain.read(donorSlot) } catch {
                throw withdraw(record, .keychainAccessDenied, dwellBasis: dwellBasis)
            }
            guard BorrowRecovery.shareStartAllowed(donor: donorBlob, now: now()) else {
                throw withdraw(record, .shareGrantExpiring, dwellBasis: dwellBasis)
            }
        }
        record = advanced(record, to: .intent(.park))
        do { try records.write(record) } catch { throw MutationFault.borrowRefused(.recordWriteFailed) }

        // 여기부터 타입 없는 오류만 던진다.
        try await write(ccBlob, to: parking)
        try vault { () throws(VaultError) in
            try store.captureAndSave(from: donorDocument, slug: donorSlug)
            try store.captureAndSave(from: laneDocument, slug: home)
            try adoption.adopt(home: home)
        }

        // intent/inject 부터 기증자 슬롯 비우기까지는 레인과 기증자 설정 디렉터리의 갱신 잠금을 반환과 같은
        // 순서(레인 다음 기증자)로 쥔 채 한다. 기증자 슬롯의 판독과 레인 주입 사이에 레인 CLI 나 사용량
        // 수집기의 토큰 갱신이 기증자 grant 를 회전시키면, 레인은 이미 회전된 리프레시 토큰을 받고 비운 기증자
        // 슬롯은 갱신의 되쓰기로 되살아난다. 잠금을 얻지 못하면 키체인에 쓰지 않은 채 기록이 `intent/park` 에
        // 남는다 — 기증자 슬롯 판독이 실패한 경우와 같은 자리다.
        try await Self.withRefreshLock(configDir: target.configDir, whenHeld: {}) {
            try await Self.withRefreshLock(configDir: donor.configDir, whenHeld: {}) {
                // intent/inject.
                let donorBlob = try await read(donorSlot)
                let donorObject = try object(donorBlob, slot: donorSlot)
                guard LoginCredentialProjection.projectGrant(donorBlob) != nil else {
                    throw BorrowMechanismError.donorCredentialUnusable(slot: donorSlot)
                }
                record = advanced(record, to: .intent(.inject))
                try writeRecord(record)
                let injected = Self.encode(KeychainRebindMechanism.injectingOAuth(from: donorObject, into: ccObject))
                try await writeLive(injected, target: target)
                try rebindDocument(target, to: donorSlug)

                // 공유는 `intent/empty` 를 건너뛰고 기증자 슬롯을 그대로 둔다.
                guard !record.share else { return }

                // intent/empty — 비우기 전에 기증자 슬롯이 아직 주입한 사본을 들고 있는지 다시 본다.
                var recheck = try await read(donorSlot)
                if !BorrowRecovery.sameOAuth(recheck, injected) {
                    recheck = try await read(donorSlot)
                    guard BorrowRecovery.sameOAuth(recheck, injected) else {
                        throw BorrowMechanismError.injectionRecheckMismatch
                    }
                }
                var emptied = try object(recheck, slot: donorSlot)
                _ = emptied.remove(KeychainRebindMechanism.oauthKey)
                record = advanced(record, to: .intent(.empty))
                try writeRecord(record)
                try await write(Self.encode(emptied), to: donorSlot)
            }
        }

        // 공유는 기증자 슬롯을 그대로 둔 채 정상 상태로 선다.
        if record.share {
            record = advanced(record, to: .borrowed(.shared))
            record.notBeforeEpoch = nil
            try writeRecord(record)
            return transition(lane, before: .none, after: record)
        }

        // borrowed/settle.
        record = settling(record, to: .borrowed(.settle))
        try writeRecord(record)
        return transition(lane, before: .none, after: record)
    }

    /// 쓰기 전 거부의 철회. 되돌린 `none` 기록은 승인이 돌려준 직전 체류 기준을 기록 시각으로 싣는다 —
    /// 레인을 건드리기 전에 끝난 시도라 체류를 다시 시작하지 않는다. 철회 쓰기가 실패하면 그 실패로
    /// 거부한다 — `intent/*` 가 남으면 다음 진행이 그 단계를 보고 `none` 으로 되돌린다.
    private func withdraw(_ record: BorrowRecord, _ refusal: BorrowRefusal, dwellBasis: Int64) -> MutationFault {
        do { try records.write(record.revertedToNone(at: dwellBasis)) } catch {
            return .borrowRefused(.recordWriteFailed)
        }
        return .borrowRefused(refusal)
    }

    // MARK: - 반환

    private func unborrow(_ lane: LaneID) async throws -> BorrowTransition {
        let target = try laneTarget(lane)
        switch BorrowRecovery.unborrowStep(records.read(), now: now()) {
        case .refuse(let refusal):
            throw MutationFault.borrowRefused(refusal)
        case .idle(let phase):
            return BorrowTransition(lane: lane, before: phase, after: phase, donorID: nil, notBeforeEpoch: nil)
        case .startReturn(let record):
            return try await returnFromWriteback(record, target: target)
        case .continueReturn(let record, let stage):
            return try await continueReturn(record, stage: stage, target: target)
        case .pairing, .abort, .settleBorrowed, .settleReturning, .publish, .share, .resolveConvert:
            // 반환 갈래는 이 일곱을 만들지 않는다.
            throw BorrowMechanismError.unsupportedIntent
        }
    }

    private func continueReturn(_ record: BorrowRecord, stage: BorrowPhase.Returning,
                                target: LaneTarget) async throws -> BorrowTransition {
        switch stage {
        case .writeback:
            return try await returnFromWriteback(record, target: target)
        case .reinject:
            return try await resumeReinject(record, target: target)
        case .settle, .publish:
            throw BorrowMechanismError.unsupportedIntent
        }
    }

    /// `returning/writeback` → `reinject` → `settle`. 되쓰기부터 레인 슬롯 쓰기까지를 레인 CLI 의 갱신 잠금
    /// 한 번의 보유 안에서 한다 — 잠금이 쥐어진 동안 갱신 중인 grant 를 기증자 슬롯에 되쓰지 않고, 잠금 전에
    /// 끝난 저장은 되쓰기가 기증자 슬롯에 옮긴 뒤 덮는다.
    private func returnFromWriteback(_ start: BorrowRecord, target: LaneTarget) async throws -> BorrowTransition {
        var record = start
        let donorSlot = slotOfDonor(try donorDirectory(record))
        let homeSlug = try homeSlug(record)
        let parking = VaultSlotNaming.accountSlot(slug: homeSlug, account: target.liveSlot.account)
        // 반환 변형 안에서 파킹 슬롯은 재주입 전까지 쓰이지 않으므로 한 번 읽어 되쓰기 확인과 재주입이 함께 쓴다.
        let parked = try await read(parking)
        try await Self.withRefreshLock(configDir: target.configDir, whenHeld: { try holdAtWriteback(start) }) {
            var written = try await writeBack(&record, target: target, donorSlot: donorSlot, parked: parked)
            // 덮기 전 재판독 — 그사이 cc 가 갱신됐으면 그 사본을 한 번 더 되쓴다.
            var current = try await read(target.liveSlot)
            if !BorrowRecovery.sameOAuth(current, written) {
                written = try await writeBack(&record, target: target, donorSlot: donorSlot, parked: parked)
                current = try await read(target.liveSlot)
                guard BorrowRecovery.sameOAuth(current, written) else {
                    throw MutationFault.borrowStepFailed(.recheckMismatch)
                }
            }
            record = advanced(record, to: .returning(.reinject))
            try writeRecord(record)
            try await reinjectLaneSlot(parked, parking: parking, into: current, target: target)
        }
        try rebindDocument(target, to: homeSlug)
        record = settling(record, to: .returning(.settle))
        try writeRecord(record)
        return transition(target.lane, before: start.phase, after: record)
    }

    /// cc 의 `claudeAiOauth` 를 기증자 슬롯에 되쓰고 쓴 블롭을 돌려준다. cc 에 grant 가 없거나 cc 가
    /// 기증자의 것이라는 증명이 없으면 쓰지 않고 분쟁이다. 홈 사본(`parked`)은 새로 읽지 않는다.
    private func writeBack(_ record: inout BorrowRecord, target: LaneTarget,
                           donorSlot: KeychainSlot, parked: Data) async throws -> Data {
        let before = laneUuid(target)
        let current = try await read(target.liveSlot)
        let donorBlob = try await read(donorSlot)
        let after = laneUuid(target)
        guard LoginCredentialProjection.projectGrant(current) != nil else {
            throw MutationFault.borrowSlotDisputed(BorrowDisputeReport(lane: target.lane, phase: record.phase,
                                                                       slot: .lane))
        }
        // 홈 계보의 grant 를 기증자 슬롯에 쓰지 않는다 — 기증자의 refresh 토큰을 덮게 된다.
        let reading = BorrowRecovery.LaneReading(
            c: current, p: parked, s: donorBlob, laneUuidBefore: before, laneUuidAfter: after,
            homeUuid: snapshotUuid(try homeSlug(record)), donorUuid: snapshotUuid(try donorSlug(record)),
            anchorEpoch: 0)
        guard BorrowRecovery.writeBackAllowed(reading) else {
            throw MutationFault.borrowSlotDisputed(BorrowDisputeReport(lane: target.lane, phase: record.phase,
                                                                       slot: .lane))
        }
        if record.share {
            return try await shareWriteBack(&record, reading: reading, laneSlot: target.liveSlot,
                                            donorSlot: donorSlot)
        }
        let written = Self.encode(KeychainRebindMechanism.injectingOAuth(
            from: try object(current, slot: target.liveSlot), into: try object(donorBlob, slot: donorSlot)))
        record = advanced(record, to: .returning(.writeback))
        try writeRecord(record)
        try await write(written, to: donorSlot)
        return written
    }

    /// 공유 반환의 되쓰기. 공유 중 기증자 슬롯은 도는 단계가 갱신했을 수 있으므로, 기증자 디렉터리의 갱신
    /// 잠금 아래에서 슬롯을 다시 읽어 빈 봉투이거나 cc 사본이 엄격히 늦게 만료될 때만 쓴다. 기증자 사본이 살아
    /// 있지 않으면 cc 사본이 살아 있고 판독의 레인 문서가 두 번 모두 기증자일 때 빈 봉투처럼 덮는다. 쓰지 않으면 cc
    /// 사본을 그대로 돌려줘, 덮기 전 재판독이 cc 가 판독 뒤 바뀌지 않았는지만 본다. 잠금을 얻지 못하면 기록을
    /// 되쓰기 단계에 두고 단계 실패로 끝난다.
    private func shareWriteBack(_ record: inout BorrowRecord, reading: BorrowRecovery.LaneReading,
                                laneSlot: KeychainSlot, donorSlot: KeychainSlot) async throws -> Data {
        let donorDir = try donorDirectory(record)
        let held = record
        let current = reading.c
        var written = current
        try await Self.withRefreshLock(configDir: donorDir, whenHeld: { try holdAtWriteback(held) }) {
            let fresh = try await read(donorSlot)
            record = advanced(record, to: .returning(.writeback))
            try writeRecord(record)
            guard BorrowRecovery.shareWriteBackAllowed(lane: current, donor: fresh,
                                                       laneUuidBefore: reading.laneUuidBefore,
                                                       laneUuidAfter: reading.laneUuidAfter,
                                                       donorUuid: reading.donorUuid) else { return }
            let restored = Self.encode(KeychainRebindMechanism.injectingOAuth(
                from: try object(current, slot: laneSlot), into: try object(fresh, slot: donorSlot)))
            try await write(restored, to: donorSlot)
            written = restored
        }
        return written
    }

    /// 크래시가 `returning/reinject` 에 남긴 반환을 이어 간다. cc 가 아직 기증자 grant 면 다시 넣고,
    /// 홈 계보면 문서·바인딩만 마저 하고, 그 밖은 쓰지 않고 분쟁이다. 기증자 정숙의 기준은 지금이다 —
    /// 크래시 난 프로세스가 cc 에 언제 썼는지 묶어 주는 기록 시각이 없다. 재주입이 갱신 잠금을 얻지 못하면
    /// 기록을 되쓰기 단계로 옮긴다.
    private func resumeReinject(_ start: BorrowRecord, target: LaneTarget) async throws -> BorrowTransition {
        var record = start
        let homeSlug = try homeSlug(record)
        let parking = VaultSlotNaming.accountSlot(slug: homeSlug, account: target.liveSlot.account)
        let reading = try await laneReading(record, target: target, anchor: now())
        switch BorrowRecovery.lineage(reading) {
        case .home:
            try rebindDocument(target, to: homeSlug)
        case .donor:
            try await Self.withRefreshLock(configDir: target.configDir, whenHeld: { try holdAtWriteback(start) }) {
                record = advanced(record, to: .returning(.reinject))
                try writeRecord(record)
                try await reinjectLaneSlot(reading.p, parking: parking, into: reading.c, target: target)
            }
            try rebindDocument(target, to: homeSlug)
        case .notHome, .homeUnproven:
            throw MutationFault.borrowSlotDisputed(BorrowDisputeReport(lane: target.lane, phase: start.phase,
                                                                       slot: .lane))
        }
        record = settling(record, to: .returning(.settle))
        try writeRecord(record)
        return transition(target.lane, before: start.phase, after: record)
    }

    /// 홈 사본의 `claudeAiOauth` 를 cc 에 넣는다. 레인 CLI 의 갱신 잠금을 쥔 안에서 부르고, 레인 문서·바인딩은
    /// 잠금을 푼 뒤 호출자가 홈으로 돌린다.
    private func reinjectLaneSlot(_ parked: Data, parking: KeychainSlot, into current: Data,
                                  target: LaneTarget) async throws {
        let restored = KeychainRebindMechanism.injectingOAuth(from: try object(parked, slot: parking),
                                                              into: try object(current, slot: target.liveSlot))
        try await writeLive(Self.encode(restored), target: target)
    }

    /// 재주입이 갱신 잠금을 얻지 못했을 때 기록을 `returning/writeback` 에 둔다. 잠금이 쥐어진 동안 레인 CLI 가
    /// 회전된 기증자 grant 를 저장했을 수 있으므로, 다음 시도는 그것을 기증자 슬롯에 되쓴 뒤 재주입한다. 이미
    /// 그 단계면 다시 쓰지 않아 잠금이 남는 동안 기록 시각이 그대로다.
    private func holdAtWriteback(_ record: BorrowRecord) throws {
        guard record.phase != .returning(.writeback) else { return }
        try writeRecord(advanced(record, to: .returning(.writeback)))
    }

    /// 설정 디렉터리 하나(레인이나 공유 기증자)의 CLI 갱신 잠금 두 디렉터리를 CLI 와 같은 순서로 쥔 채 `body`
    /// 를 한다. 새 잠금은 설정 디렉터리 안의 `.oauth_refresh.lock`, 옛 잠금은 그 디렉터리 실경로 뒤에 `.lock`
    /// 을 붙인 것이다. CLI 의
    /// 비교 후 저장은 이 잠금 안에서 일어나므로 저장이 `body` 의 판독과 쓰기 사이에 끼지 못한다. 해제는
    /// `body` 의 성공·실패·분쟁과 무관하게 옛 잠금 → 새 잠금 순으로 한다. 어느 잠금이든 얻지 못하면 이미 잡은
    /// 잠금을 푼 뒤 `whenHeld`(키체인을 쓰지 않는 기록 이동)를 하고 단계 실패로 끝난다. 자기가 만들지 않은
    /// 잠금은 지우지도 인계하지도 않는다.
    ///
    /// cc-lane 이 만든 잠금 디렉터리에는 보유자 표지(``lockHolderAttribute`` 확장 속성, 값은 pid 와 그
    /// 프로세스의 시작 epoch 초)를 단다. 디렉터리 안에 파일을 두지 않으므로 레인 CLI 의 `rmdir` 인계는 그대로
    /// 동작하고, 확장 속성은 mtime 을 바꾸지 않아 CLI 의 오래됨 판정도 그대로다. 각 잠금을 쥐기 직전, 그
    /// 경로에 표지가 있고 보유자의 죽음이 증명되면(``lockHolderIsLive``) 지운다 — 판단 근거는 나이가 아니라
    /// 보유자의 죽음이고, 표지가 없거나 해석할 수 없는 잠금은 건드리지 않는다. 같은 레인의 차용 변형은 조정자의
    /// 레인 락 안에서만 돌므로 두 cc-lane 프로세스가 같은 잠금을 함께 회수하지 않는다. 남는 경우는 표지를 달기
    /// 전 순간의 죽음과 레인 CLI 가 쥔 채 죽은 잠금이며, 이것은 지금처럼 CLI 의 다음 갱신이 인계한다.
    ///
    /// 인스턴스 상태를 쓰지 않는 모듈 안 공용 함수다. 사용량 수집기의 토큰 갱신기도 같은 잠금을 이
    /// 함수로 쥐어, CLI 의 갱신·차용 변형과 같은 순서·같은 코드로 서로를 막는다.
    ///
    /// 해제는 그 경로가 아직 이 보유가 만든 디렉터리(같은 장치·inode, 같은 보유자 표지)일 때만 지운다. 보유가
    /// 길어져 레인 CLI 가 잠금을 인계했으면 그 자리의 디렉터리는 CLI 의 것이라 지우지 않는다.
    static func withRefreshLock(configDir: String, whenHeld: () throws -> Void,
                                _ body: () async throws -> Void) async throws {
        let fresh = URL(fileURLWithPath: configDir, isDirectory: true)
            .appendingPathComponent(".oauth_refresh.lock").path
        let legacy = Self.realPath(configDir) + ".lock"
        let freshHold: HeldRefreshLock
        switch Self.takeLock(fresh) {
        case .failure(let refused):
            try whenHeld()
            throw refused
        case .success(let hold):
            freshHold = hold
        }
        let legacyHold: HeldRefreshLock
        switch Self.takeLock(legacy) {
        case .failure(let refused):
            freshHold.release()
            try whenHeld()
            throw refused
        case .success(let hold):
            legacyHold = hold
        }
        defer { freshHold.release() }
        defer { legacyHold.release() }
        try await body()
    }

    /// 쥔 잠금 디렉터리 하나. 만든 직후의 장치·inode 와 단 보유자 표지를 기억한다.
    private struct HeldRefreshLock {
        let path: String
        /// 만든 직후 `lstat` 으로 잰 장치와 inode. 재지 못했으면 `nil` 이고, 그때는 확인 없이 지운다.
        let identity: (device: dev_t, inode: ino_t)?
        let mark: String?

        /// 경로가 아직 이 보유의 디렉터리일 때만 지운다.
        func release() {
            if let identity {
                var now = stat()
                guard lstat(path, &now) == 0, now.st_dev == identity.device, now.st_ino == identity.inode,
                      KeychainBorrowMechanism.holderMark(path) == mark
                else { return }
            }
            _ = rmdir(path)
        }
    }

    /// 잠금 디렉터리를 만든다. 얻지 못하면 던질 단계 실패를 돌려준다. 문자열에 경로를 싣지 않는다.
    private static func takeLock(_ path: String) -> Result<HeldRefreshLock, MutationFault> {
        reclaimIfHolderDied(path)
        guard mkdir(path, 0o700) != 0 else {
            var made = stat()
            let identity = lstat(path, &made) == 0 ? (device: made.st_dev, inode: made.st_ino) : nil
            return .success(HeldRefreshLock(path: path, identity: identity, mark: markHolder(path)))
        }
        let reason = errno == EEXIST ? "레인 CLI 갱신 잠금이 쥐어져 있다" : "레인 CLI 갱신 잠금을 만들 수 없다"
        return .failure(.borrowStepFailed(.step(.other(reason))))
    }

    /// cc-lane 이 만든 갱신 잠금의 보유자 표지 — 잠금 디렉터리의 확장 속성 이름.
    static let lockHolderAttribute = "cc-lane.app.refresh-lock-holder"

    /// 표지의 보유자가 살아 있는지. 죽었다고 판정하는 것은 pid 가 없거나, 시작 시각을 알 수 있고 표지의
    /// 것과 다를 때(pid 재사용)뿐이다. 표지를 해석할 수 없거나 시작 시각을 모르면 살아 있다 — 죽음을 증명할
    /// 근거가 없고, 틀리는 방향이 「쥐어진 잠금 아래에서 레인 슬롯을 씀」이다.
    static func lockHolderIsLive(_ mark: String, probe: any ProcessProbing) -> Bool {
        let fields = mark.split(separator: " ", omittingEmptySubsequences: false)
        guard fields.count == 2, let pid = pid_t(fields[0]), pid > 0, let started = Int64(fields[1]) else {
            return true
        }
        guard probe.isAlive(pid) else { return false }
        guard let actual = probe.startEpochSecond(of: pid) else { return true }
        return actual == started
    }

    /// 쥔 잠금에 이 프로세스를 보유자로 적고, 단 표지를 돌려준다. 실패해도 잠금은 쥔 것이므로 그대로 간다 —
    /// 그 잠금만 회수 대상이 되지 못하고, 돌려주는 값은 `nil` 이다.
    private static func markHolder(_ path: String) -> String? {
        let pid = getpid()
        guard let started = SystemProcessProbe().startEpochSecond(of: pid) else { return nil }
        let mark = "\(pid) \(started)"
        let value = Array(mark.utf8)
        guard setxattr(path, lockHolderAttribute, value, value.count, 0, XATTR_NOFOLLOW) == 0 else { return nil }
        return mark
    }

    /// 경로의 보유자 표지. 디렉터리가 없거나 표지가 없으면 `nil`.
    private static func holderMark(_ path: String) -> String? {
        var buffer = [UInt8](repeating: 0, count: 64)
        let size = getxattr(path, lockHolderAttribute, &buffer, buffer.count, 0, XATTR_NOFOLLOW)
        guard size > 0 else { return nil }
        return String(decoding: buffer.prefix(size), as: UTF8.self)
    }

    /// 보유자가 죽은 cc-lane 의 잠금을 지운다. 확인과 지우기 사이에 디렉터리가 바뀌었으면(inode·표지)
    /// 아무것도 하지 않는다. 비어 있지 않은 디렉터리는 `rmdir` 이 지우지 않는다.
    private static func reclaimIfHolderDied(_ path: String) {
        var before = stat()
        guard lstat(path, &before) == 0, before.st_mode & S_IFMT == S_IFDIR,
              let mark = holderMark(path), !lockHolderIsLive(mark, probe: SystemProcessProbe())
        else { return }
        var again = stat()
        guard lstat(path, &again) == 0, again.st_dev == before.st_dev, again.st_ino == before.st_ino,
              holderMark(path) == mark
        else { return }
        _ = rmdir(path)
    }

    /// POSIX 실경로. 얻지 못하면 주어진 경로다 — 레인 CLI 가 옛 잠금 경로를 정하는 방식과 같다.
    /// Foundation 의 심볼릭 링크 풀이는 `/private` 접두를 지워 실경로와 달라지므로 쓰지 않는다.
    private static func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    // MARK: - 진행

    private func reconcile(_ lane: LaneID) async throws -> BorrowTransition {
        let target = try laneTarget(lane)
        let at = now()
        switch BorrowRecovery.reconcileStep(records.read(), now: at) {
        case .refuse(let refusal):
            throw MutationFault.borrowRefused(refusal)
        case .idle(let phase):
            return BorrowTransition(lane: lane, before: phase, after: phase, donorID: nil, notBeforeEpoch: nil)
        case .pairing:
            return try reconcilePairing(target, at: at)
        case .abort(let record, let stage):
            return try await runAbort(record, stage: stage, target: target)
        case .settleBorrowed(let record):
            let reading = try await laneReading(record, target: target, anchor: at)
            switch BorrowRecovery.borrowedSettle(reading) {
            case .dispute(let slot):
                throw MutationFault.borrowSlotDisputed(BorrowDisputeReport(lane: lane, phase: record.phase, slot: slot))
            case .steady:
                var next = advanced(record, to: .borrowed(.steady))
                next.notBeforeEpoch = nil
                try writeRecord(next)
                return transition(lane, before: record.phase, after: next)
            }
        case .settleReturning(let record):
            // 기증자 정숙의 기준 시각은 기록 시각이다 — 재주입이 cc 에 쓴 뒤에 찍힌다. 고정되는 것은 기준
            // 시각뿐이고 cc·홈 사본·기증자 슬롯은 판정마다 새로 읽으므로, 기증자 슬롯이 바뀌면 판정도 바뀐다.
            // 설치된 CLI 는 갱신 잠금을 쥔 뒤 슬롯을 다시 읽어 쥔 access 토큰과 다르면 갱신을 버리고, 결과
            // 저장은 보낸 리프레시 토큰이 아직 슬롯에 있을 때만 한다. 재주입 쓰기는 그 잠금 아래에서 하므로
            // 저장이 재주입 쓰기를 걸칠 수 없다. 반환 경로는 되쓰기의 판독과 덮기 전 재판독도 같은 보유 안이라,
            // 잠금 전에 끝난 저장은 기증자 슬롯에 옮겨진 뒤 덮이고, 잠금을 얻지 못하면 기록이 되쓰기 단계에 남아
            // 다음 시도가 그 저장을 되쓴다. 재개·중단 경로는 판정의 판독이 잠금 밖이라 판독과 잠금 사이에 끝난
            // 저장 위에는 홈을 쓴다. 재주입 뒤에 시작된 갱신은 재주입된 홈 grant 를 받아들인다. 기록 시각 전에
            // 시작된 만기 갱신은 그 출발 세대가 레인 CLI 의 갱신 창(`LoginJudgePolicy.cliRefreshWindow`, 정숙
            // 여유 이하임을 시험이 고정한다) 안에 있었으므로, 그 세대와 그것의 사본인 기증자 슬롯은 기록 시각 뒤
            // 여유 안에 만료돼 정숙 단계에서 걸린다. 남는 것은 잠금 인계 경로(cc-lane 의 보유가 7.5초 넘게 멈춰
            // CLI 가 잠금을 인계한 경우)와 옛 빌드의 재주입이 남긴 묶인 기록, 모델 밖 쓰기 주체, 오래된 CLI
            // 프로세스이며 로컬 판독으로는 홈과 가를 수 없다. 이 기준은 설치된 CLI 의 재판독·비교 후 저장과 갱신
            // 잠금 규약에 기대므로 CLI 를 올리면 다시 잰다.
            let reading = try await laneReading(record, target: target, anchor: record.writtenAtEpoch)
            var next: BorrowRecord
            switch BorrowRecovery.returningSettle(reading, attempt: record.attempt) {
            case .dispute(let slot):
                throw MutationFault.borrowSlotDisputed(BorrowDisputeReport(lane: lane, phase: record.phase, slot: slot))
            case .publish:
                try await refreshParking(reading, home: try homeSlug(record), target: target)
                next = advanced(record, to: .returning(.publish))
            case .writeback(let attempt):
                next = advanced(record, to: .returning(.writeback))
                next.attempt = attempt
            }
            next.notBeforeEpoch = nil
            try writeRecord(next)
            return transition(lane, before: record.phase, after: next)
        case .publish(let record):
            do { try publisher.publishOnce(now: Date(timeIntervalSince1970: TimeInterval(at))) } catch {
                throw MutationFault.borrowStepFailed(.publishFailed)
            }
            try writeRecord(record.revertedToNone(at: now()))
            return BorrowTransition(lane: lane, before: record.phase, after: .none, donorID: record.donor?.id,
                                    notBeforeEpoch: nil)
        case .startReturn(let record):
            return try await returnFromWriteback(record, target: target)
        case .continueReturn(let record, let stage):
            return try await continueReturn(record, stage: stage, target: target)
        case .share(let record):
            return try await shareCheck(record, target: target)
        case .resolveConvert(let record):
            return try await resolveConvert(record, target: target)
        }
    }

    // MARK: - 공유 점검

    /// `borrowed/shared` 의 공유 점검. 기증자 디렉터리를 다시 재어 idle 이면 옮김으로 전환하고, 아니면 두
    /// 사본을 "더 새것이 이긴다" 로 맞춘 뒤 cc 사본의 남은 수명이 공유 종료 여유 아래면 같은 변형 안에서
    /// 반환을 시작한다. idle 이어도 cc 가 기증자 grant 를 쥐었다고 증명할 수 없으면 전환하지 않고 맞추기와
    /// 종료 판정으로 간다 — 살아 있지 않은 cc 는 그 판정이 반환으로 보낸다.
    private func shareCheck(_ record: BorrowRecord, target: LaneTarget) async throws -> BorrowTransition {
        let donorDir = try donorDirectory(record)
        if case .idle = census.liveness(of: donorDir),
           let converted = try await convertShare(record, target: target) {
            return converted
        }
        let (lane, sync) = try await syncShare(record, target: target)
        guard BorrowRecovery.shareEnding(lane: lane, now: now()) else {
            return BorrowTransition(lane: target.lane, before: record.phase, after: record.phase,
                                    donorID: record.donor?.id, notBeforeEpoch: nil, shareSync: sync)
        }
        let returned = try await returnFromWriteback(record, target: target)
        return BorrowTransition(lane: returned.lane, before: returned.before, after: returned.after,
                                donorID: returned.donorID, notBeforeEpoch: returned.notBeforeEpoch, shareSync: sync)
    }

    /// 공유 판정의 재료와 그 판정들. 모두 이번 판정을 위해 새로 읽은 값이다.
    private struct ShareReading {
        let c: Data
        let s: Data
        let laneUuidBefore: String
        let laneUuidAfter: String
        let donorUuid: String

        var sync: BorrowShareSync? {
            BorrowRecovery.shareSync(lane: c, donor: s, laneUuidBefore: laneUuidBefore, laneUuidAfter: laneUuidAfter,
                                     donorUuid: donorUuid)
        }

        var convertInject: Bool {
            BorrowRecovery.shareConvertInject(lane: c, donor: s, laneUuidBefore: laneUuidBefore,
                                              laneUuidAfter: laneUuidAfter, donorUuid: donorUuid)
        }

        var convertProven: Bool {
            BorrowRecovery.shareConvertProven(lane: c, donor: s, laneUuidBefore: laneUuidBefore,
                                              laneUuidAfter: laneUuidAfter, donorUuid: donorUuid)
        }

        /// 레인 문서를 두 번 모두 읽었고, 두 읽기가 같은 계정이며, 그 계정이 기증자가 아니다.
        var laneIsAnotherAccount: Bool {
            !donorUuid.isEmpty && !laneUuidBefore.isEmpty && laneUuidBefore == laneUuidAfter
                && laneUuidAfter != donorUuid
        }
    }

    /// 레인 문서 → cc → 기증자 슬롯 → 레인 문서 순으로 읽는다.
    private func shareReading(target: LaneTarget, donorSlot: KeychainSlot,
                              donorUuid: String) async throws -> ShareReading {
        let before = laneUuid(target)
        let current = try await read(target.liveSlot)
        let donorBlob = try await read(donorSlot)
        let after = laneUuid(target)
        return ShareReading(c: current, s: donorBlob, laneUuidBefore: before, laneUuidAfter: after,
                            donorUuid: donorUuid)
    }

    /// 두 사본을 한 번 맞추고 맞춘 뒤의 cc 사본과 쓴 방향을 돌려준다. 쓰기마다 받는 쪽 디렉터리의 갱신 잠금을
    /// 쥔 안에서 두 슬롯과 레인 문서를 다시 읽고 다시 판정한다 — 판정이 바뀌었으면 쓰지 않는다. 기록은 쓰지 않는다.
    private func syncShare(_ record: BorrowRecord,
                           target: LaneTarget) async throws -> (lane: Data, sync: BorrowShareSync?) {
        let donorSlot = slotOfDonor(try donorDirectory(record))
        let donorUuid = snapshotUuid(try donorSlug(record))
        func judge() async throws -> ShareReading {
            try await shareReading(target: target, donorSlot: donorSlot, donorUuid: donorUuid)
        }
        let first = try await judge()
        var lane = first.c
        var written: BorrowShareSync?
        switch first.sync {
        case nil:
            break
        case .laneToDonor?:
            try await Self.withRefreshLock(configDir: try donorDirectory(record), whenHeld: {}) {
                let again = try await judge()
                lane = again.c
                guard again.sync == .laneToDonor else { return }
                let next = KeychainRebindMechanism.injectingOAuth(from: try object(again.c, slot: target.liveSlot),
                                                                  into: try object(again.s, slot: donorSlot))
                try await write(Self.encode(next), to: donorSlot)
                written = .laneToDonor
            }
        case .donorToLane?:
            try await Self.withRefreshLock(configDir: target.configDir, whenHeld: {}) {
                let again = try await judge()
                lane = again.c
                guard again.sync == .donorToLane else { return }
                let next = Self.encode(KeychainRebindMechanism.injectingOAuth(
                    from: try object(again.s, slot: donorSlot), into: try object(again.c, slot: target.liveSlot)))
                try await writeLive(next, target: target)
                lane = next
                written = .donorToLane
            }
        }
        return (lane, written)
    }

    /// 공유를 옮김으로 바꾼다. 쓰기 전에 한 번 읽어 cc 가 기증자 grant 를 쥐었거나 넣어 쥐게 할 수 있다고
    /// 판정되지 않으면 아무것도 쓰지 않는다 — 레인 문서가 다른 계정이면 레인 분쟁이고(기록이 그대로라 컨트롤러의
    /// 감속이 걸린다), 그 밖에는 `nil` 을 돌려준다. 판정되면 `borrowed/convert` 를 먼저 써 어디서 끊겨도
    /// ``resolveConvert(_:target:)`` 가 키체인 쓰기 없이 바로잡게 한다. 레인 갱신 잠금 아래에서 기증자 사본이 더
    /// 새것이거나 cc 사본이 살아 있지 않으면 기증자 사본을 cc 에 넣고, 기증자 디렉터리 갱신 잠금 아래에서 센서스를
    /// 다시 재어 여전히 idle 이고 다시 읽은 두 사본이 비우기의 양성 증명을 세울 때만 기증자 슬롯을 비운 뒤 `share`
    /// 없는 `borrowed/settle` 을 쓴다. 비우지 못하면 `borrowed/shared` 로 되돌린다.
    private func convertShare(_ record: BorrowRecord, target: LaneTarget) async throws -> BorrowTransition? {
        let donorDir = try donorDirectory(record)
        let donorSlot = slotOfDonor(donorDir)
        let donorUuid = snapshotUuid(try donorSlug(record))
        func judge() async throws -> ShareReading {
            try await shareReading(target: target, donorSlot: donorSlot, donorUuid: donorUuid)
        }
        let first = try await judge()
        guard first.convertProven || first.convertInject else {
            guard !first.laneIsAnotherAccount else {
                throw MutationFault.borrowSlotDisputed(BorrowDisputeReport(lane: target.lane, phase: record.phase,
                                                                           slot: .lane))
            }
            return nil
        }
        var next = advanced(record, to: .borrowed(.convert))
        try writeRecord(next)

        var sync: BorrowShareSync?
        try await Self.withRefreshLock(configDir: target.configDir, whenHeld: {}) {
            let reading = try await judge()
            guard reading.convertInject else { return }
            let injected = KeychainRebindMechanism.injectingOAuth(from: try object(reading.s, slot: donorSlot),
                                                                  into: try object(reading.c, slot: target.liveSlot))
            try await writeLive(Self.encode(injected), target: target)
            sync = .donorToLane
        }
        var emptied = false
        try await Self.withRefreshLock(configDir: donorDir, whenHeld: {}) {
            guard case .idle = census.liveness(of: donorDir) else { return }
            let reading = try await judge()
            guard reading.convertProven else { return }
            var cleared = try object(reading.s, slot: donorSlot)
            _ = cleared.remove(KeychainRebindMechanism.oauthKey)
            try await write(Self.encode(cleared), to: donorSlot)
            emptied = true
        }
        if emptied {
            next = settling(next, to: .borrowed(.settle))
            next.share = false
        } else {
            next = advanced(next, to: .borrowed(.shared))
            next.notBeforeEpoch = nil
        }
        try writeRecord(next)
        return BorrowTransition(lane: target.lane, before: record.phase, after: next.phase, donorID: next.donor?.id,
                                notBeforeEpoch: next.notBeforeEpoch, shareSync: sync)
    }

    /// `borrowed/convert` 에 남은 전환을 바로잡는다. 키체인을 쓰지 않는다 — 기증자 슬롯이 빈 봉투면 비우기가
    /// 끝난 것이므로 `share` 없는 `borrowed/settle`, 아니면 `borrowed/shared` 로 되돌린다.
    private func resolveConvert(_ record: BorrowRecord, target: LaneTarget) async throws -> BorrowTransition {
        let donorBlob = try await read(slotOfDonor(try donorDirectory(record)))
        var next: BorrowRecord
        if BorrowRecovery.isEmptyEnvelope(donorBlob) {
            next = settling(record, to: .borrowed(.settle))
            next.share = false
        } else {
            next = advanced(record, to: .borrowed(.shared))
            next.notBeforeEpoch = nil
        }
        try writeRecord(next)
        return transition(target.lane, before: record.phase, after: next)
    }

    /// 기록이 없거나 `none` 인데 레인이 풀 밖 슬러그에 묶여 있으면 차용 기록을 다시 만든다.
    private func reconcilePairing(_ target: LaneTarget, at: Int64) throws -> BorrowTransition {
        let read = records.read()
        let before: BorrowPhase
        switch read {
        case .valid(let record): before = record.phase
        case .absent, .corrupt: before = .none
        }
        let pool = try vault { () throws(VaultError) in try store.loadPool() }
        switch HomeAdoption.pairing(record: read, pool: pool, lane: target.lane) {
        case .corrupt:
            throw MutationFault.borrowRefused(.recordCorrupt)
        case .consistent:
            return BorrowTransition(lane: target.lane, before: before, after: before, donorID: nil, notBeforeEpoch: nil)
        case .orphanBorrowBinding(let slug):
            switch HomeAdoption.reconstruct(lane: target.lane, donorSlug: slug, laneConfigDir: target.configDir,
                                            adoption: adoption.read(), inventory: inventory(),
                                            usage: QuotaGroupMap.readUsage(at: usageFile), identity: identity,
                                            now: at, nonce: nonce()) {
            case .dispute(let report):
                throw MutationFault.borrowSlotDisputed(report)
            case .record(let record):
                try writeRecord(record)
                return transition(target.lane, before: before, after: record)
            }
        }
    }

    // MARK: - 계보 판독

    /// 계보 판정의 재료를 새로 읽는다. 레인 문서 → cc → 홈 사본 → 기증자 → 레인 문서 순이다. 문서 읽기는
    /// 파일 읽기라 키체인 실행 수를 늘리지 않는다.
    private func laneReading(_ record: BorrowRecord, target: LaneTarget,
                             anchor: Int64) async throws -> BorrowRecovery.LaneReading {
        let homeSlug = try homeSlug(record)
        let donorSlug = try donorSlug(record)
        let donorSlot = slotOfDonor(try donorDirectory(record))
        let parking = VaultSlotNaming.accountSlot(slug: homeSlug, account: target.liveSlot.account)
        let before = laneUuid(target)
        let current = try await read(target.liveSlot)
        let parked = try await read(parking)
        let donorBlob = try await read(donorSlot)
        let after = laneUuid(target)
        return BorrowRecovery.LaneReading(c: current, p: parked, s: donorBlob, laneUuidBefore: before,
                                          laneUuidAfter: after, homeUuid: snapshotUuid(homeSlug),
                                          donorUuid: snapshotUuid(donorSlug), anchorEpoch: anchor)
    }

    /// 레인 문서의 계정 uuid. 읽지 못하면 "".
    private func laneUuid(_ target: LaneTarget) -> String {
        guard let document = try? document(target) else { return "" }
        return LaneDocumentIO.accountUuid(of: document)
    }

    /// 볼트 문서 사본의 계정 uuid. 읽지 못하면 "".
    private func snapshotUuid(_ slug: AccountSlug) -> String {
        guard let snapshot = try? store.load(slug: slug) else { return "" }
        return Self.accountUuid(of: snapshot)
    }

    /// 홈으로 확정된 cc 의 `claudeAiOauth` 만 볼트 홈 슬롯에 옮긴다. 바이트로 같으면 건너뛴다 — 크래시 뒤
    /// 재실행의 멱등점이다. 쓴 뒤 cc 를 다시 읽어 판정 때와 다르면 기록을 쓰지 않고 단계를 유지한다.
    private func refreshParking(_ reading: BorrowRecovery.LaneReading, home: AccountSlug,
                                target: LaneTarget) async throws {
        guard !BorrowRecovery.sameOAuth(reading.c, reading.p) else { return }
        let parking = VaultSlotNaming.accountSlot(slug: home, account: target.liveSlot.account)
        let refreshed = KeychainRebindMechanism.injectingOAuth(from: try object(reading.c, slot: target.liveSlot),
                                                               into: try object(reading.p, slot: parking))
        try await write(Self.encode(refreshed), to: parking)
        let recheck = try await read(target.liveSlot)
        guard BorrowRecovery.sameOAuth(recheck, reading.c) else {
            throw MutationFault.borrowStepFailed(.recheckMismatch)
        }
    }

    // MARK: - 중단 표 실행

    /// 기록의 `intent/*` 단계로 중단 표를 실행한다. 판독은 홈 사본부터 한다.
    private func runAbort(_ record: BorrowRecord, stage: BorrowPhase.Intent,
                          target: LaneTarget) async throws -> BorrowTransition {
        guard BorrowRecovery.abortNeedsReads(stage) else {
            try writeRecord(record.revertedToNone(at: now()))
            return BorrowTransition(lane: target.lane, before: record.phase, after: .none,
                                    donorID: record.donor?.id, notBeforeEpoch: nil)
        }
        let homeSlug = try homeSlug(record)
        let donorSlug = try donorSlug(record)
        let donorSlot = slotOfDonor(try donorDirectory(record))
        let parking = VaultSlotNaming.accountSlot(slug: homeSlug, account: target.liveSlot.account)
        let readsDocuments = stage == .empty
        let parked = try await read(parking)
        let firstUuid = readsDocuments ? LaneDocumentIO.accountUuid(of: try document(target)) : nil
        let current = try await read(target.liveSlot)
        let donorBlob = try await read(donorSlot)
        let secondUuid = readsDocuments ? LaneDocumentIO.accountUuid(of: try document(target)) : nil
        let snapshotUuid: String?
        if readsDocuments, BorrowRecovery.isEmptyEnvelope(donorBlob) {
            snapshotUuid = Self.accountUuid(of: try vault { () throws(VaultError) in try store.load(slug: donorSlug) })
        } else {
            snapshotUuid = nil
        }
        let reading = BorrowRecovery.AbortReading(stage: stage, c: current, s: donorBlob, p: parked,
                                                  laneDoc1Uuid: firstUuid, laneDoc2Uuid: secondUuid,
                                                  donorSnapshotUuid: snapshotUuid)
        switch BorrowRecovery.abortRow(reading) {
        case .revertToNone:
            try writeRecord(record.revertedToNone(at: now()))
            return BorrowTransition(lane: target.lane, before: record.phase, after: .none,
                                    donorID: record.donor?.id, notBeforeEpoch: nil)
        case .reinjectHome:
            try await Self.withRefreshLock(configDir: target.configDir, whenHeld: { try holdAtWriteback(record) }) {
                try await reinjectLaneSlot(parked, parking: parking, into: current, target: target)
            }
            try rebindDocument(target, to: homeSlug)
        case .writeBackThenReinject:
            let restoredDonor = KeychainRebindMechanism.injectingOAuth(
                from: try object(current, slot: target.liveSlot), into: try object(donorBlob, slot: donorSlot))
            try await Self.withRefreshLock(configDir: target.configDir, whenHeld: { try holdAtWriteback(record) }) {
                try await write(Self.encode(restoredDonor), to: donorSlot)
                try await reinjectLaneSlot(parked, parking: parking, into: current, target: target)
            }
            try rebindDocument(target, to: homeSlug)
        case .dispute(let slot):
            throw MutationFault.borrowSlotDisputed(BorrowDisputeReport(lane: target.lane, phase: record.phase,
                                                                       slot: slot))
        }
        let next = settling(record, to: .returning(.settle))
        try writeRecord(next)
        return transition(target.lane, before: record.phase, after: next)
    }

    // MARK: - 문서와 바인딩

    /// 볼트 사본을 레인 문서에 되살리며 세대를 올리고(한 번의 쓰기), 풀 바인딩을 그 슬러그와 새 세대로 옮긴다.
    private func rebindDocument(_ target: LaneTarget, to slug: AccountSlug) throws(BorrowMechanismError) {
        let document = try document(target)
        let snapshot = try vault { () throws(VaultError) in try store.load(slug: slug) }
        let next = LaneGenerationWriter.laneGeneration(of: document) + 1
        do {
            try LaneDocumentIO.write(LaneGenerationWriter.write(next, into: snapshot.restore(into: document)),
                                     to: target.documentURL)
        } catch { throw .rebind(error) }
        var pool = try vault { () throws(VaultError) in try store.loadPool() }
        let binding = PoolFile.Binding(lane: target.lane.rawValue, slug: slug.rawValue, generation: next)
        if let index = pool.bindings.firstIndex(where: { $0.lane == target.lane.rawValue }) {
            pool.bindings[index] = binding
        } else {
            pool.bindings.append(binding)
        }
        try vault { () throws(VaultError) in try store.savePool(pool) }
    }

    private func verifyBinding(_ lane: LaneID, slug: AccountSlug) throws {
        let target = try laneTarget(lane)
        let document = try document(target)
        let snapshot = try vault { () throws(VaultError) in try store.load(slug: slug) }
        guard LaneDocumentIO.accountUuid(of: document) == Self.accountUuid(of: snapshot) else {
            throw BorrowMechanismError.verifyMismatch("레인 문서의 계정이 기대한 사본의 것이 아니다")
        }
        let pool = try vault { () throws(VaultError) in try store.loadPool() }
        let binding = pool.bindings.first { $0.lane == lane.rawValue }
        guard binding?.slug == slug.rawValue,
              binding?.generation == LaneGenerationWriter.laneGeneration(of: document)
        else { throw BorrowMechanismError.verifyMismatch("풀 바인딩이 레인 문서와 다르다") }
    }

    private func generation(_ target: LaneTarget) throws -> Int64 {
        LaneGenerationWriter.laneGeneration(of: try document(target))
    }

    // MARK: - 기록

    private func heldRecord() throws -> BorrowRecord {
        guard case .valid(let record) = records.read() else { throw BorrowMechanismError.recordUnreadable }
        return record
    }

    private func advanced(_ record: BorrowRecord, to phase: BorrowPhase) -> BorrowRecord {
        var next = record
        next.phase = phase
        next.writtenAtEpoch = now()
        return next
    }

    private func settling(_ record: BorrowRecord, to phase: BorrowPhase) -> BorrowRecord {
        var next = advanced(record, to: phase)
        next.notBeforeEpoch = next.writtenAtEpoch + BorrowRecovery.settleSeconds
        return next
    }

    private func writeRecord(_ record: BorrowRecord) throws(BorrowMechanismError) {
        do { try records.write(record) } catch { throw .recordWriteFailed }
    }

    private func transition(_ lane: LaneID, before: BorrowPhase, after record: BorrowRecord) -> BorrowTransition {
        BorrowTransition(lane: lane, before: before, after: record.phase, donorID: record.donor?.id,
                         notBeforeEpoch: record.notBeforeEpoch)
    }

    private func homeSlug(_ record: BorrowRecord) throws(BorrowMechanismError) -> AccountSlug {
        guard let raw = record.home, let slug = AccountSlug(raw) else { throw .recordIncomplete }
        return slug
    }

    private func donorSlug(_ record: BorrowRecord) throws(BorrowMechanismError) -> AccountSlug {
        guard let raw = record.donor?.id, let slug = AccountSlug(raw) else { throw .recordIncomplete }
        return slug
    }

    private func donorDirectory(_ record: BorrowRecord) throws(BorrowMechanismError) -> String {
        guard let directory = record.donor?.configDir else { throw .recordIncomplete }
        return directory
    }

    // MARK: - 레인

    private struct LaneTarget {
        let lane: LaneID
        let liveSlot: KeychainSlot
        let documentURL: URL
        /// 기록의 `lane_config_dir` 로 쓰는 축자 경로.
        let configDir: String
    }

    private func laneTarget(_ lane: LaneID) throws(BorrowMechanismError) -> LaneTarget {
        guard let slot = liveSlots[lane] else { throw .rebind(.noLiveSlot(lane: lane.rawValue)) }
        let root: URL
        do { root = try env.laneConfigRoot(lane.rawValue) } catch { throw .rebind(.unknownLane(lane.rawValue)) }
        return LaneTarget(lane: lane, liveSlot: slot, documentURL: LaneConfigLayout(root: root).documentFile,
                          configDir: root.path)
    }

    private func document(_ target: LaneTarget) throws(BorrowMechanismError) -> JSONObject {
        do { return try LaneDocumentIO.read(target.documentURL) } catch { throw .rebind(error) }
    }

    private static func documentFile(_ configDir: String) -> URL {
        LaneConfigLayout(root: URL(fileURLWithPath: configDir, isDirectory: true)).documentFile
    }

    private static func accountUuid(of snapshot: AccountSnapshot) -> String {
        LaneDocumentIO.accountUuid(of: snapshot.restore(into: JSONObject()))
    }

    // MARK: - 키체인

    private static func encode(_ object: JSONObject) -> Data {
        CanonJSON.encodeToData(.object(object), .compact)
    }

    private func object(_ blob: Data, slot: KeychainSlot) throws(BorrowMechanismError) -> JSONObject {
        guard case .object(let object)? = try? CanonJSON.parse(blob) else {
            throw .credentialNotAnObject(slot: slot)
        }
        return object
    }

    private func read(_ slot: KeychainSlot) async throws(BorrowMechanismError) -> Data {
        do { return try await keychain.read(slot) } catch { throw .keychain(error) }
    }

    private func write(_ blob: Data, to slot: KeychainSlot) async throws(BorrowMechanismError) {
        do { try await keychain.write(blob, to: slot) } catch { throw .keychain(error) }
    }

    /// 레인 라이브 슬롯 쓰기. 쓰기가 성공한 직후 레인 자격 파일의 수정 시각을 올려 떠 있는 세션이 키체인을
    /// 다시 읽게 한다. 쓰기가 던지면 갱신하지 않는다. 신호는 던지지 않으므로 교체의 성패를 바꾸지 않는다.
    private func writeLive(_ blob: Data, target: LaneTarget) async throws(BorrowMechanismError) {
        try await write(blob, to: target.liveSlot)
        credentialsSignal.send(lane: target.lane, configDir: target.configDir)
    }

    private func vault<T>(_ body: () throws(VaultError) -> T) throws(BorrowMechanismError) -> T {
        do { return try body() } catch { throw .vault(error) }
    }
}
