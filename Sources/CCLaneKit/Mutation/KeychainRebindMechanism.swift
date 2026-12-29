import Foundation
import os

/// 재바인딩 기전의 실패. 자격 증명 바이트를 싣지 않는다 — 슬롯과 경로만 싣는다.
enum RebindMechanismError: Error, Equatable, Sendable {
    case unsupportedIntent
    case invalidSlug(String)
    case unknownLane(String)
    case noLiveSlot(lane: String)
    case laneNotBound(lane: String)
    case accountNotInPool(slug: String)
    /// 레인 문서가 가리키는 계정이 풀 바인딩 계정이 아니다 — 다른 도구가 레인을 바꿔 두었다.
    case laneAccountMismatch(lane: String, boundSlug: String)
    case documentUnreadable(path: String)
    case documentUnparsable(path: String)
    case documentWriteFailed(path: String)
    case credentialNotAnObject(slot: KeychainSlot)
    case vault(VaultError)
    case keychain(KeychainError)
    case backupMissing(lane: String)
    case backupCorrupt(path: String)
    case cacheRemovalFailed(path: String)
    case verifyMismatch(String)
    /// 레인의 CLI 갱신 잠금을 쥐지 못했다(이미 쥐어졌거나 만들 수 없음). 키체인·문서·풀 파일에 아무것도 쓰지 않았다.
    case refreshLockUnavailable(lane: String)
}

/// 대화형 재바인딩의 기전. 조정자가 레인 락 안에서 부른다.
///
/// 순서가 계약이다:
/// 0. 레인 문서의 계정이 풀 바인딩 계정인지 확인한다 — 아무것도 쓰기 전이다. 레거시 도구가 레인을
///    다른 계정으로 바꿔 둔 채면, 2 의 capture-out 이 그 계정의 자격 증명과 계정 키를 바인딩
///    계정 이름으로 파킹해 두 계정이 뒤바뀐다. 바인딩 계정에 대조할 스냅샷이 없어도, 로그인한
///    레인이면 거절한다.
/// 1. 되돌릴 기록(이전 계정·계정 키 스냅샷·generation 쌍)을 vault 에 남긴다.
/// 2. capture-out — 라이브 자격 증명을 **현재** 계정의 파킹 슬롯으로, 문서의 계정 키를 그 계정의
///    스냅샷으로 옮긴다. 토큰은 쓰는 동안 갱신되므로, 옮기지 않고 넘어가면 이 계정의 최신 토큰이
///    사라진다.
/// 3. inject — 대상 계정 파킹 슬롯의 `claudeAiOauth` **하나만** 라이브 슬롯으로 옮긴다. `mcpOAuth`
///    는 레인의 것이라 그대로 둔다. 값이 null 로 있으면 null 이 값으로 옮겨지고, 없으면 지운다.
/// 4. 문서의 계정 키를 대상 스냅샷으로 다시 쓰고 레인 generation 을 올린다 — 한 번의 원자적 쓰기다.
/// 5. 풀 파일의 바인딩을 갱신하고, 1 의 기록에 착지를 적고, 주입된 레인 캐시 파일을 지운다.
///
/// 롤백은 이전 계정의 토큰을 라이브로 되돌리기 **전에**, 레인이 쓰는 동안 갱신된 라이브의
/// `claudeAiOauth` 를 대상 계정의 파킹 슬롯으로 옮긴다 — capture-out 과 같은 이유다.
///
/// 대상 파킹 슬롯은 capture-out **뒤에** 읽는다. 같은 계정으로 재바인딩하면 capture-out 이 바로
/// 그 슬롯을 갱신하므로, 먼저 읽은 값을 inject 하면 방금 옮긴 최신 토큰을 낡은 토큰으로 덮는다.
///
/// 레거시 도구에 양보한 generation 필드는 읽지도 쓰지도 않는다. 문서 쓰기는 계정 키 17개와
/// 레인 generation 키만 바꾸고, 나머지 키는 바이트 그대로 지나간다.
final class KeychainRebindMechanism: MutationMechanism {
    private let env: EngineEnv
    private let keychain: any KeychainStore
    private let liveSlots: [LaneID: KeychainSlot]
    private let cacheFiles: [String]
    private let credentialsSignal: LaneCredentialsSignal
    /// 이번 프로세스에서 시작한 apply 가 vault·키체인·문서 중 무엇이든 썼는지. 쓰기 전에 실패한
    /// apply 의 자동 롤백이 **앞선** 재바인딩의 기록을 되돌리지 않게 하는 유일한 표지다.
    private let attempts = OSAllocatedUnfairLock<[LaneID: Bool]>(initialState: [:])

    /// - Parameters:
    ///   - liveSlots: 레인별 라이브 자격 증명 슬롯. 슬롯 이름은 레인 설정 디렉터리 경로에서 오므로
    ///     조립 지점이 계산해 넘긴다.
    ///   - cacheFiles: 재바인딩 뒤 레인 설정 디렉터리에서 지울 파일 이름. 기본은 비어 있다.
    ///     경로 구분자나 `.`·`..` 를 담은 이름은 받지 않는다 — 지우기는 레인 디렉터리 바로 아래로만
    ///     닿아야 한다.
    ///   - credentialsSignal: 라이브 슬롯 쓰기가 성공할 때마다 레인 자격 파일의 수정 시각을 올리고 기록한다.
    init(env: EngineEnv, keychain: any KeychainStore, liveSlots: [LaneID: KeychainSlot],
         cacheFiles: [String] = [], credentialsSignal: LaneCredentialsSignal = .disabled) {
        precondition(cacheFiles.allSatisfy { !$0.isEmpty && !$0.contains("/") && $0 != "." && $0 != ".." },
                     "레인 캐시 파일은 레인 설정 디렉터리 바로 아래의 이름이어야 한다")
        self.env = env
        self.keychain = keychain
        self.liveSlots = liveSlots
        self.cacheFiles = cacheFiles
        self.credentialsSignal = credentialsSignal
    }

    private var store: AccountSnapshotStore { AccountSnapshotStore(layout: env.vault) }

    // MARK: - MutationMechanism

    func observe(_ lane: LaneID) throws -> LaneObservation {
        let pool = try vault { () throws(VaultError) in try store.loadPool() }
        guard let binding = pool.bindings.first(where: { $0.lane == lane.rawValue }) else {
            throw RebindMechanismError.laneNotBound(lane: lane.rawValue)
        }
        let document = try LaneDocumentIO.read(try documentFile(lane))
        return LaneObservation(lane: lane, boundSlug: binding.slug,
                               boundAccountUuid: LaneDocumentIO.accountUuid(of: document),
                               laneGeneration: Int(LaneGenerationWriter.laneGeneration(of: document)))
    }

    func apply(_ intent: MutationIntent, spawn: BoundChildSpawner) async throws -> MutationApplyResult {
        guard case .rebind(let lane, let targetRaw) = intent else { throw RebindMechanismError.unsupportedIntent }
        attempts.withLock { $0[lane] = false }

        guard let target = AccountSlug(targetRaw) else { throw RebindMechanismError.invalidSlug(targetRaw) }
        let liveSlot = try liveSlot(lane)
        let documentURL = try documentFile(lane)
        // 첫 쓰기 전에 구해 두어 라이브 슬롯 쓰기 뒤의 갱신 단계가 던질 일이 없게 한다.
        let configDir = try laneConfigDir(lane)
        let layout = env.vault
        try vault { () throws(VaultError) in try VaultBootstrap.ensure(layout) }
        var pool = try vault { () throws(VaultError) in try store.loadPool() }
        let current = try boundSlug(pool, lane)
        guard pool.accounts.contains(where: { $0.slug == target.rawValue }) else {
            throw RebindMechanismError.accountNotInPool(slug: target.rawValue)
        }
        let targetSnapshot = try vault { () throws(VaultError) in try store.load(slug: target) }
        let document = try LaneDocumentIO.read(documentURL)
        // 0. 문서의 계정이 바인딩 계정인지 — 여기까지는 아무것도 쓰지 않았다.
        try requireBoundAccount(document, lane: lane, bound: current)
        let before = LaneGenerationWriter.laneGeneration(of: document)
        let after = before + 1

        // 라이브 슬롯 판독부터 풀 바인딩 변경까지는 레인의 CLI 갱신 잠금 안이다. 그 사이 레인 CLI 나 사용량
        // 수집기의 토큰 갱신이 라이브 슬롯을 되쓰면 capture-out 이 낡은 토큰을 파킹하고, 수집기는 바인딩이
        // 바뀌기 전 계정으로 자격의 주인을 판정한다. 잠금을 얻지 못하면 아무것도 쓰지 않고 끝난다.
        let rewritten = try await Self.withLaneRefreshLock(configDir: configDir, lane: lane) { () async throws -> JSONObject in
            let liveBlob = try await read(liveSlot)
            let liveObject = try credentialObject(liveBlob, slot: liveSlot)

            // 1. 되돌릴 기록. 여기부터는 롤백이 이 기록을 본다.
            var backup = RebindBackup(lane: lane, previousSlug: current, targetSlug: target,
                                      generationBefore: before, generationAfter: after,
                                      snapshot: AccountSnapshot.capture(from: document), restoredGeneration: nil)
            try writeBackup(backup)
            attempts.withLock { $0[lane] = true }

            // 2. capture-out.
            try await write(liveBlob, to: parkingSlot(current, liveSlot))
            _ = try vault { () throws(VaultError) in try store.captureAndSave(from: document, slug: current) }

            // 3. inject.
            let targetParking = parkingSlot(target, liveSlot)
            let targetObject = try credentialObject(try await read(targetParking), slot: targetParking)
            let injected = Self.injectingOAuth(from: targetObject, into: liveObject)
            try await writeLive(CanonJSON.encodeToData(.object(injected), .compact), to: liveSlot, lane: lane,
                                configDir: configDir)

            // 4. 계정 키와 generation — 한 번의 쓰기.
            let rewritten = LaneGenerationWriter.write(after, into: targetSnapshot.restore(into: document))
            try LaneDocumentIO.write(rewritten, to: documentURL)

            // 5. 바인딩.
            Self.bind(&pool, lane: lane, slug: target, generation: after)
            try vault { () throws(VaultError) in try store.savePool(pool) }
            // 착지 표시. 재결속은 이미 끝났으므로 이 쓰기의 실패는 결과를 바꾸지 않는다 — 표시가 없는 백업은
            // 풀 바인딩으로 착지를 판정한다.
            backup.phase = .applied
            try? writeBackup(backup)
            return rewritten
        }
        try removeCaches(lane)

        attempts.withLock { $0[lane] = nil }
        return .rebound(LaneBinding(lane: lane, slug: target.rawValue,
                                    boundAccountUuid: LaneDocumentIO.accountUuid(of: rewritten),
                                    generationAfter: Int(after)))
    }

    func rollback(_ lane: LaneID, spawn: BoundChildSpawner) async throws -> RollbackEffect {
        let documentURL = try documentFile(lane)
        // 첫 쓰기 전에 구해 두어 라이브 슬롯 쓰기 뒤의 갱신 단계가 던질 일이 없게 한다.
        let configDir = try laneConfigDir(lane)
        let wroteNothing = attempts.withLock { state -> Bool in
            defer { state[lane] = nil }
            return state[lane] == false
        }
        if wroteNothing {
            // 이번 apply 는 아무것도 쓰기 전에 실패했다. 디스크의 기록은 앞선 재바인딩의 것이다.
            let document = try LaneDocumentIO.read(documentURL)
            return RollbackEffect(restoredGeneration: Int(LaneGenerationWriter.laneGeneration(of: document)))
        }

        guard var backup = try readBackup(lane) else {
            throw RebindMechanismError.backupMissing(lane: lane.rawValue)
        }
        let liveSlot = try liveSlot(lane)
        let document = try LaneDocumentIO.read(documentURL)
        let live = LaneGenerationWriter.laneGeneration(of: document)
        if let restored = backup.restoredGeneration, live == restored {
            return RollbackEffect(restoredGeneration: Int(restored))
        }
        let documentWasRewritten: Bool
        switch live {
        case backup.generationAfter:  documentWasRewritten = true
        case backup.generationBefore: documentWasRewritten = false
        default:
            let expectedUuid = (try? store.load(slug: backup.targetSlug)).map(Self.accountUuid(of:)) ?? ""
            throw MutationFault.rollbackRefusedLaneDrifted(LaneDriftReport(
                lane: lane, expectedPostAccountUuid: expectedUuid,
                liveAccountUuid: LaneDocumentIO.accountUuid(of: document),
                expectedGenerationAfter: Int(backup.generationAfter), liveLaneGeneration: Int(live)))
        }

        // 문서가 다시 쓰였다면 레인은 지금 대상 계정의 것이어야 한다. generation 이 그대로여도 계정이
        // 다르면 누군가 레인을 다른 계정으로 바꿨다 — 그 라이브 토큰을 대상 계정 이름으로 파킹하면
        // 두 계정이 뒤바뀌므로, 아무것도 쓰지 않고 거절한다.
        if documentWasRewritten {
            let expectedUuid = Self.accountUuid(of: try vault { () throws(VaultError) in
                try store.load(slug: backup.targetSlug)
            })
            let liveUuid = LaneDocumentIO.accountUuid(of: document)
            guard liveUuid == expectedUuid else {
                throw MutationFault.rollbackRefusedLaneDrifted(LaneDriftReport(
                    lane: lane, expectedPostAccountUuid: expectedUuid, liveAccountUuid: liveUuid,
                    expectedGenerationAfter: Int(backup.generationAfter), liveLaneGeneration: Int(live)))
            }
        }

        // 라이브 슬롯 판독부터 풀 바인딩 복원과 백업 표시까지는 재결속과 같은 레인 갱신 잠금 안이다.
        return try await Self.withLaneRefreshLock(configDir: configDir, lane: lane) { () async throws -> RollbackEffect in
            try await restore(&backup, lane: lane, liveSlot: liveSlot, document: document, documentURL: documentURL,
                              live: live, documentWasRewritten: documentWasRewritten, configDir: configDir)
        }
    }

    /// 롤백의 판독과 쓰기 구간. 레인 갱신 잠금 안에서만 부른다.
    ///
    /// 던질 수 있는 판독을 모두 마친 뒤 백업에 복원 시작을 적고, 그 다음에야 슬롯·문서·풀을 쓴다. 그 사이에는
    /// 풀 바인딩이 아직 대상 계정을 가리켜도 라이브 슬롯이 이전 계정 것일 수 있어, 슬롯의 주인을 판정하는 쪽이
    /// 이 표시를 보고 물러난다. 표시를 적지 못하면 아무것도 쓰지 않은 채 던진다.
    private func restore(_ backup: inout RebindBackup, lane: LaneID, liveSlot: KeychainSlot, document: JSONObject,
                         documentURL: URL, live: Int64, documentWasRewritten: Bool,
                         configDir: String) async throws -> RollbackEffect {
        // 자격 증명 — inject 가 일어났을 때만 되돌린다. 문서가 다시 쓰였다면 inject 는 그 앞에서
        // 이미 끝났고, 아니라면 라이브 슬롯이 대상 계정의 토큰을 들고 있는지로 가른다.
        let liveObject = try credentialObject(try await read(liveSlot), slot: liveSlot)
        let targetParking = parkingSlot(backup.targetSlug, liveSlot)
        let targetObject = try credentialObject(try await read(targetParking), slot: targetParking)
        var previousObject: JSONObject?
        if documentWasRewritten || liveObject.get(Self.oauthKey) == targetObject.get(Self.oauthKey) {
            let previousParking = parkingSlot(backup.previousSlug, liveSlot)
            previousObject = try credentialObject(try await read(previousParking), slot: previousParking)
        }
        var pool = try vault { () throws(VaultError) in try store.loadPool() }

        backup.phase = .restoring
        backup.restoredGeneration = nil
        try writeBackup(backup)

        if let previousObject {
            // 레인이 대상 계정으로 쓰이는 동안 갱신된 토큰은 라이브에만 있다. 덮기 전에 그 `claudeAiOauth`
            // 하나만 대상 파킹 슬롯으로 옮긴다 — 블롭째 옮기면 레인의 `mcpOAuth` 가 계정 슬롯으로 번진다.
            // 파킹 쓰기가 라이브 덮기보다 먼저라, 그 사이에 끊겨도 최신 토큰은 라이브에 남고 재시도가
            // 같은 값을 다시 옮긴다. 라이브가 이미 이전 계정 토큰이면 앞선 시도가 덮기까지 마친 것이므로
            // 옮기지 않는다 — 옮기면 이전 계정 토큰이 대상 계정 이름으로 파킹된다.
            let liveOAuth = liveObject.get(Self.oauthKey)
            if documentWasRewritten, liveOAuth != targetObject.get(Self.oauthKey),
               liveOAuth != previousObject.get(Self.oauthKey) {
                let parked = Self.injectingOAuth(from: liveObject, into: targetObject)
                try await write(CanonJSON.encodeToData(.object(parked), .compact), to: targetParking)
            }
            let restoredLive = Self.injectingOAuth(from: previousObject, into: liveObject)
            try await writeLive(CanonJSON.encodeToData(.object(restoredLive), .compact), to: liveSlot, lane: lane,
                                configDir: configDir)
        }

        // 문서 — generation 은 되돌리지 않고 앞으로 올린다. 되돌리면 같은 generation 값이 다른
        // 계정을 뜻하게 되어, 그 값을 기대값으로 든 CAS 가 틀린 상태에서 통과한다.
        let restored: Int64
        if documentWasRewritten {
            restored = live + 1
            let reverted = LaneGenerationWriter.write(restored, into: backup.snapshot.restore(into: document))
            try LaneDocumentIO.write(reverted, to: documentURL)
        } else {
            restored = live
        }

        Self.bind(&pool, lane: lane, slug: backup.previousSlug, generation: restored)
        try vault { () throws(VaultError) in try store.savePool(pool) }

        backup.restoredGeneration = restored
        backup.phase = nil
        try writeBackup(backup)
        return RollbackEffect(restoredGeneration: Int(restored))
    }

    func verify(_ intent: MutationIntent, spawn: BoundChildSpawner) async throws {
        switch intent {
        case .rebind(let lane, let targetRaw):
            guard let target = AccountSlug(targetRaw) else { throw RebindMechanismError.invalidSlug(targetRaw) }
            let pool = try vault { () throws(VaultError) in try store.loadPool() }
            let binding = pool.bindings.first { $0.lane == lane.rawValue }
            guard binding?.slug == target.rawValue else {
                throw RebindMechanismError.verifyMismatch("풀 바인딩이 대상 계정이 아니다")
            }
            let document = try LaneDocumentIO.read(try documentFile(lane))
            guard LaneGenerationWriter.laneGeneration(of: document) == binding?.generation else {
                throw RebindMechanismError.verifyMismatch("레인 generation 이 바인딩과 다르다")
            }
            let snapshot = try vault { () throws(VaultError) in try store.load(slug: target) }
            guard AccountSnapshot.capture(from: document) == snapshot else {
                throw RebindMechanismError.verifyMismatch("계정 키가 대상 스냅샷과 다르다")
            }
            let liveSlot = try liveSlot(lane)
            let liveObject = try credentialObject(try await read(liveSlot), slot: liveSlot)
            let targetParking = parkingSlot(target, liveSlot)
            let targetObject = try credentialObject(try await read(targetParking), slot: targetParking)
            guard liveObject.get(Self.oauthKey) == targetObject.get(Self.oauthKey) else {
                throw RebindMechanismError.verifyMismatch("라이브 자격 증명이 대상 계정의 것이 아니다")
            }
        case .rollback(let lane):
            guard let backup = try readBackup(lane), let restored = backup.restoredGeneration else {
                throw RebindMechanismError.backupMissing(lane: lane.rawValue)
            }
            let document = try LaneDocumentIO.read(try documentFile(lane))
            guard LaneGenerationWriter.laneGeneration(of: document) == restored else {
                throw RebindMechanismError.verifyMismatch("롤백 뒤 generation 이 기록과 다르다")
            }
            guard AccountSnapshot.capture(from: document) == backup.snapshot else {
                throw RebindMechanismError.verifyMismatch("롤백 뒤 계정 키가 재바인딩 전과 다르다")
            }
            let pool = try vault { () throws(VaultError) in try store.loadPool() }
            guard pool.bindings.first(where: { $0.lane == lane.rawValue })?.slug == backup.previousSlug.rawValue else {
                throw RebindMechanismError.verifyMismatch("롤백 뒤 풀 바인딩이 이전 계정이 아니다")
            }
        case .refresh, .migrate, .borrow, .unborrow, .reconcileBorrow:
            throw RebindMechanismError.unsupportedIntent
        }
    }

    // MARK: - 자격 증명 블롭

    static let oauthKey = "claudeAiOauth"

    /// `source` 의 `claudeAiOauth` 를 `live` 에 옮긴다. 그 밖의 키는 `live` 의 것이 그대로 남는다.
    static func injectingOAuth(from source: JSONObject, into live: JSONObject) -> JSONObject {
        var out = live
        switch source.get(oauthKey) {
        case .present(let value): out.set(oauthKey, value)
        case .absent: _ = out.remove(oauthKey)
        }
        return out
    }

    // MARK: - 내부

    /// 레인 설정 디렉터리의 CLI 갱신 잠금 두 디렉터리를 쥔 채 `body` 를 한다. 쥐지 못하면 `body` 를 하지 않는다.
    private static func withLaneRefreshLock<T>(configDir: String, lane: LaneID,
                                               _ body: () async throws -> T) async throws -> T {
        switch try await ConfigDirRefreshLock.withLock(configDir: configDir, { _ in try await body() }) {
        case .success(let value):
            return value
        case .failure:
            throw RebindMechanismError.refreshLockUnavailable(lane: lane.rawValue)
        }
    }

    private func liveSlot(_ lane: LaneID) throws(RebindMechanismError) -> KeychainSlot {
        guard let slot = liveSlots[lane] else { throw .noLiveSlot(lane: lane.rawValue) }
        return slot
    }

    private func documentFile(_ lane: LaneID) throws(RebindMechanismError) -> URL {
        do {
            return try env.laneConfig(lane.rawValue).documentFile
        } catch {
            throw .unknownLane(lane.rawValue)
        }
    }

    /// 파킹 슬롯의 계정 자리는 라이브 슬롯의 것을 쓴다 — 같은 사용자의 키체인 항목이다.
    private func parkingSlot(_ slug: AccountSlug, _ live: KeychainSlot) -> KeychainSlot {
        VaultSlotNaming.accountSlot(slug: slug, account: live.account)
    }

    private func boundSlug(_ pool: PoolFile, _ lane: LaneID) throws(RebindMechanismError) -> AccountSlug {
        guard let raw = pool.bindings.first(where: { $0.lane == lane.rawValue })?.slug else {
            throw .laneNotBound(lane: lane.rawValue)
        }
        guard let slug = AccountSlug(raw) else { throw .invalidSlug(raw) }
        return slug
    }

    /// 레인 문서의 계정이 풀 바인딩 계정인지 확인한다.
    ///
    /// 바인딩 계정의 스냅샷이 있으면 문서의 uuid 가 그 스냅샷의 것과 같아야 한다(둘 다 비었으면
    /// 같다 — 로그인하지 않은 레인이다). 스냅샷을 읽을 수 없으면 판정할 수 없으므로 vault 에러로
    /// 거절한다.
    ///
    /// 스냅샷이 없으면 레인의 계정이 바인딩 계정인지 판정할 기준이 없다. 그대로 capture-out 하면
    /// 다른 계정의 자격 증명과 계정 키가 바인딩 계정 이름으로 저장되고, 그 뒤의 대조는 그 오염된
    /// 스냅샷을 기준으로 삼아 뒤바뀜을 정상으로 확인한다. 그래서 옮길 계정이 없는 로그인하지 않은
    /// 레인만 통과시킨다. 바인딩 계정의 첫 스냅샷은 이 기전 밖에서 마련돼야 한다.
    private func requireBoundAccount(_ document: JSONObject, lane: LaneID,
                                     bound: AccountSlug) throws(RebindMechanismError) {
        let uuid = LaneDocumentIO.accountUuid(of: document)
        let mismatch = RebindMechanismError.laneAccountMismatch(lane: lane.rawValue, boundSlug: bound.rawValue)
        guard store.snapshotExists(slug: bound) else {
            guard uuid.isEmpty else { throw mismatch }
            return
        }
        let snapshot = try vault { () throws(VaultError) in try store.load(slug: bound) }
        guard Self.accountUuid(of: snapshot) == uuid else { throw mismatch }
    }

    private static func accountUuid(of snapshot: AccountSnapshot) -> String {
        LaneDocumentIO.accountUuid(of: snapshot.restore(into: JSONObject()))
    }

    private static func bind(_ pool: inout PoolFile, lane: LaneID, slug: AccountSlug, generation: Int64) {
        let binding = PoolFile.Binding(lane: lane.rawValue, slug: slug.rawValue, generation: generation)
        if let index = pool.bindings.firstIndex(where: { $0.lane == lane.rawValue }) {
            pool.bindings[index] = binding
        } else {
            pool.bindings.append(binding)
        }
    }

    private func credentialObject(_ blob: Data, slot: KeychainSlot) throws(RebindMechanismError) -> JSONObject {
        guard let tree = try? CanonJSON.parse(blob), case .object(let object) = tree else {
            throw .credentialNotAnObject(slot: slot)
        }
        return object
    }

    private func read(_ slot: KeychainSlot) async throws(RebindMechanismError) -> Data {
        do { return try await keychain.read(slot) } catch { throw .keychain(error) }
    }

    private func write(_ blob: Data, to slot: KeychainSlot) async throws(RebindMechanismError) {
        do { try await keychain.write(blob, to: slot) } catch { throw .keychain(error) }
    }

    /// 레인 라이브 슬롯 쓰기. 쓰기가 성공한 직후 레인 자격 파일의 수정 시각을 올려 떠 있는 세션이 키체인을
    /// 다시 읽게 한다. 쓰기가 던지면 갱신하지 않는다. 신호는 던지지 않으므로 재결속의 성패를 바꾸지 않는다.
    private func writeLive(_ blob: Data, to slot: KeychainSlot, lane: LaneID,
                           configDir: String) async throws(RebindMechanismError) {
        try await write(blob, to: slot)
        credentialsSignal.send(lane: lane, configDir: configDir)
    }

    /// 레인 설정 디렉터리 경로. 캐시 지우기와 같은 유도·같은 오류다.
    private func laneConfigDir(_ lane: LaneID) throws(RebindMechanismError) -> String {
        do { return try env.laneConfigRoot(lane.rawValue).path } catch { throw .unknownLane(lane.rawValue) }
    }

    private func vault<T>(_ body: () throws(VaultError) -> T) throws(RebindMechanismError) -> T {
        do { return try body() } catch { throw .vault(error) }
    }

    private func writeBackup(_ backup: RebindBackup) throws(RebindMechanismError) {
        let url = RebindBackup.file(in: env.vault, lane: backup.lane)
        try vault { () throws(VaultError) in try VaultFileIO.writeAtomically(backup.encoded(), to: url) }
    }

    private func readBackup(_ lane: LaneID) throws(RebindMechanismError) -> RebindBackup? {
        let url = RebindBackup.file(in: env.vault, lane: lane)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try vault { () throws(VaultError) in try VaultFileIO.read(url) }
        guard let backup = RebindBackup.decode(data), backup.lane == lane else {
            throw .backupCorrupt(path: url.path)
        }
        return backup
    }

    private func removeCaches(_ lane: LaneID) throws(RebindMechanismError) {
        let root: URL
        do { root = try env.laneConfigRoot(lane.rawValue) } catch { throw .unknownLane(lane.rawValue) }
        for name in cacheFiles {
            let url = root.appendingPathComponent(name)
            guard FileNode.at(url) != .absent else { continue }
            do { try FileManager.default.removeItem(at: url) } catch { throw .cacheRemovalFailed(path: url.path) }
        }
    }
}
