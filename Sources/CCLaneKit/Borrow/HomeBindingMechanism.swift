import Foundation
import os

/// 홈 결합의 타입 없는 실패. 0단계 뒤의 실패는 모두 이것으로 나가 조정자의 자동 롤백으로 간다.
/// 자격 증명 바이트를 싣지 않는다 — 슬롯과 경로만 싣는다.
enum HomeBindingError: Error, Equatable, Sendable {
    case vault(VaultError)
    case keychain(KeychainError)
    case documentUnreadable(path: String)
    case verifyMismatch(String)
}

/// 레인 cc 를 홈 계정에 결합한다. CLI 전용 조정자의 주 슬롯에 놓이며 `.migrate(lane: .cc)` 만 받는다.
///
/// 순서가 계약이다:
/// 0. 아무것도 쓰기 전에 타입 있는 거부만 한다 — 대화형 예약 cc 행이 없으면 `homeNotReserved`, 레인
///    문서에 계정 uuid 가 없거나 라이브 슬롯이 없으면 `homeNotLoggedIn`, 레인이 다른 계정이나 풀에 없는
///    홈 슬러그에 묶여 있으면 `laneBoundElsewhere`. 홈 슬러그에 묶여 있고 그 슬러그가 풀에 있으면
///    「이미 결합됨」이라 1–4 만 하고 5 를 건너뛴다.
/// 1. 볼트 부트스트랩.
/// 2. 홈 파킹 슬롯에 항목이 없을 때만 비밀 없는 빈 봉투 `{}` 를 만든다. 있으면 건드리지 않는다.
/// 3. 레인 문서의 계정 키를 홈 스냅숏으로 남긴다.
/// 4. 홈 슬러그 파일(adopt-home)을 쓴다.
/// 5. 풀에 홈 계정과 레인 바인딩을 한 번에 쓴다. 바인딩 세대는 레인 문서의 현재 세대 그대로다.
///
/// 1–4 는 다시 해도 같은 결과라, 반쯤 된 결합은 다시 부르면 고쳐진다. 롤백은 5 가 쓴 풀만 되돌리고,
/// 만든 파킹 항목·스냅숏·홈 슬러그 파일은 남긴다 — 비밀이 없고, 다시 결합하면 그대로 쓰인다.
final class HomeBindingMechanism: MutationMechanism {
    /// 5 단계가 풀에 쓴 것과 그 직전 상태. 롤백은 이것이 있고 현재 바인딩이 쓴 것과 같을 때만 되돌린다.
    struct PoolWrite: Equatable, Sendable {
        let written: PoolFile.Binding
        let previous: PoolFile.Binding?
        let accountWasNew: Bool
    }

    private let env: EngineEnv
    private let keychain: any KeychainStore & KeychainItemCreating
    private let liveSlot: KeychainSlot
    private let inventory: @Sendable () -> [InventoryAccount]?
    /// 이번 프로세스의 apply 가 풀에 쓴 것. 조정자는 같은 의도의 롤백을 병합 없이 여러 번 돌 수 있으므로,
    /// 되돌린 뒤 지워 두 번째 롤백이 아무것도 쓰지 않게 한다.
    private let poolWrite = OSAllocatedUnfairLock<PoolWrite?>(initialState: nil)

    /// - Parameters:
    ///   - liveSlot: 레인 cc 의 라이브 자격 증명 슬롯. 조립 지점이 계산해 넘긴다.
    ///   - inventory: 인벤토리 판독. 읽지 못했으면 `nil` 이다.
    init(env: EngineEnv, keychain: any KeychainStore & KeychainItemCreating, liveSlot: KeychainSlot,
         inventory: @escaping @Sendable () -> [InventoryAccount]?) {
        self.env = env
        self.keychain = keychain
        self.liveSlot = liveSlot
        self.inventory = inventory
    }

    private var store: AccountSnapshotStore { AccountSnapshotStore(layout: env.vault) }

    /// 시험이 롤백 조건을 관측하는 창.
    var rememberedPoolWrite: PoolWrite? { poolWrite.withLock { $0 } }

    // MARK: - MutationMechanism

    /// 리바인드의 기대값 비교 이음매라 홈 결합은 쓰지 않는다.
    func observe(_ lane: LaneID) throws -> LaneObservation {
        throw MutationFault.borrowRefused(.wiringAbsent)
    }

    func apply(_ intent: MutationIntent, spawn: BoundChildSpawner) async throws -> MutationApplyResult {
        guard case .migrate(let lane) = intent, lane == .cc else {
            throw MutationFault.borrowRefused(.wiringAbsent)
        }
        // 0. 쓰기 전 — 타입 있는 거부만 던진다.
        let home = try reservedHome()
        let documentURL = try documentFile(lane)
        guard let document = try? LaneDocumentIO.read(documentURL),
              !LaneDocumentIO.accountUuid(of: document).isEmpty
        else { throw MutationFault.borrowRefused(.homeNotLoggedIn) }
        guard (try? await keychain.entryExists(liveSlot)) == true else {
            throw MutationFault.borrowRefused(.homeNotLoggedIn)
        }
        let before = try poolBeforeWrites()
        var alreadyBound = false
        if let bound = before.bindings.first(where: { $0.lane == lane.rawValue }) {
            guard bound.slug == home.slug.rawValue,
                  before.accounts.contains(where: { $0.slug == bound.slug })
            else { throw MutationFault.borrowRefused(.laneBoundElsewhere) }
            alreadyBound = true
        }
        let generation = LaneGenerationWriter.laneGeneration(of: document)
        let binding = LaneBinding(lane: lane, slug: home.slug.rawValue,
                                  boundAccountUuid: LaneDocumentIO.accountUuid(of: document),
                                  generationAfter: Int(generation))

        // 여기부터 타입 없는 오류만 던진다.
        // 1. 볼트.
        let layout = env.vault
        try vault { () throws(VaultError) in try VaultBootstrap.ensure(layout) }
        // 2. 홈 파킹 항목 — 없을 때만 빈 봉투.
        let parking = parkingSlot(home.slug)
        let parked = try await exists(parking)
        if !parked {
            do { try await keychain.createItem(Data("{}".utf8), at: parking) } catch { throw HomeBindingError.keychain(error) }
        }
        // 3. 홈 스냅숏.
        try vault { () throws(VaultError) in _ = try store.captureAndSave(from: document, slug: home.slug) }
        // 4. adopt-home.
        try vault { () throws(VaultError) in try HomeAdoption(layout: layout).adopt(home: home.slug) }
        if alreadyBound { return .migrated(binding) }

        // 5. 풀 쓰기 한 번.
        var pool = try vault { () throws(VaultError) in try store.loadPool() }
        let written = PoolFile.Binding(lane: lane.rawValue, slug: home.slug.rawValue, generation: generation)
        let previous = pool.bindings.first { $0.lane == lane.rawValue }
        let accountWasNew = !pool.accounts.contains { $0.slug == home.slug.rawValue }
        if accountWasNew {
            pool.accounts.append(PoolFile.Account(slug: home.slug.rawValue, label: home.label,
                                                  credentialService: parking.service))
        }
        if let index = pool.bindings.firstIndex(where: { $0.lane == lane.rawValue }) {
            pool.bindings[index] = written
        } else {
            pool.bindings.append(written)
        }
        let next = pool
        try vault { () throws(VaultError) in try store.savePool(next) }
        poolWrite.withLock {
            $0 = PoolWrite(written: written, previous: previous, accountWasNew: accountWasNew)
        }
        return .migrated(binding)
    }

    /// 5 단계가 쓴 풀만 되돌린다. 남긴 값이 없거나 현재 바인딩이 쓴 것과 다르면 아무것도 쓰지 않는다.
    func rollback(_ lane: LaneID, spawn: BoundChildSpawner) async throws -> RollbackEffect {
        if let remembered = poolWrite.withLock({ $0 }) {
            var pool = try vault { () throws(VaultError) in try store.loadPool() }
            if let index = pool.bindings.firstIndex(where: { $0.lane == lane.rawValue }),
               pool.bindings[index] == remembered.written {
                if let previous = remembered.previous {
                    pool.bindings[index] = previous
                } else {
                    pool.bindings.remove(at: index)
                    if remembered.accountWasNew {
                        pool.accounts.removeAll { $0.slug == remembered.written.slug }
                    }
                }
                let restored = pool
                try vault { () throws(VaultError) in try store.savePool(restored) }
                poolWrite.withLock { $0 = nil }
            }
        }
        let documentURL = try documentFile(lane)
        guard let document = try? LaneDocumentIO.read(documentURL) else {
            throw HomeBindingError.documentUnreadable(path: documentURL.path)
        }
        return RollbackEffect(restoredGeneration: Int(LaneGenerationWriter.laneGeneration(of: document)))
    }

    /// 바인딩, 풀 계정, 파킹 항목 존재, 스냅숏을 본다.
    func verify(_ intent: MutationIntent, spawn: BoundChildSpawner) async throws {
        guard case .migrate(let lane) = intent, lane == .cc else {
            throw MutationFault.borrowRefused(.wiringAbsent)
        }
        guard let home = Self.reservedHome(inventory()) else {
            throw HomeBindingError.verifyMismatch("대화형 예약 cc 행을 다시 읽지 못했다")
        }
        let pool = try vault { () throws(VaultError) in try store.loadPool() }
        guard pool.bindings.first(where: { $0.lane == lane.rawValue })?.slug == home.slug.rawValue else {
            throw HomeBindingError.verifyMismatch("레인 바인딩이 홈 슬러그가 아니다")
        }
        guard pool.accounts.contains(where: { $0.slug == home.slug.rawValue }) else {
            throw HomeBindingError.verifyMismatch("풀에 홈 계정이 없다")
        }
        guard try await exists(parkingSlot(home.slug)) else {
            throw HomeBindingError.verifyMismatch("홈 파킹 항목이 없다")
        }
        guard store.snapshotExists(slug: home.slug) else {
            throw HomeBindingError.verifyMismatch("홈 스냅숏이 없다")
        }
    }

    // MARK: - 0단계 판독

    struct Home: Equatable, Sendable {
        let slug: AccountSlug
        let label: String
    }

    /// 인터록의 행 시험과 같은 술어 — id `cc` 행이 정확히 하나이고 대화형 예약이며 무인 꺼짐이다.
    /// 홈 슬러그는 그 행의 id 다. 인벤토리를 읽지 못했으면 서지 않는다.
    static func reservedHome(_ inventory: [InventoryAccount]?) -> Home? {
        guard let inventory else { return nil }
        let rows = inventory.filter { $0.id == LaneID.cc.rawValue }
        guard rows.count == 1, let row = rows.first, row.interactiveReserved, row.unattended == .disabled,
              let slug = AccountSlug(row.id)
        else { return nil }
        return Home(slug: slug, label: row.label)
    }

    private func reservedHome() throws -> Home {
        guard let home = Self.reservedHome(inventory()) else { throw MutationFault.borrowRefused(.homeNotReserved) }
        return home
    }

    /// 쓰기 전의 풀. 아직 없으면 빈 풀이고, 있는데 읽히지 않으면 아무것도 쓰지 않고 거부한다.
    private func poolBeforeWrites() throws -> PoolFile {
        guard FileManager.default.fileExists(atPath: env.vault.poolFile.path) else { return .empty }
        guard let pool = try? store.loadPool() else { throw MutationFault.configCorrupt }
        return pool
    }

    private func documentFile(_ lane: LaneID) throws -> URL {
        guard let layout = try? env.laneConfig(lane.rawValue) else {
            throw MutationFault.borrowRefused(.wiringAbsent)
        }
        return layout.documentFile
    }

    // MARK: - 키체인과 볼트

    private func parkingSlot(_ slug: AccountSlug) -> KeychainSlot {
        VaultSlotNaming.accountSlot(slug: slug, account: liveSlot.account)
    }

    private func exists(_ slot: KeychainSlot) async throws(HomeBindingError) -> Bool {
        do { return try await keychain.entryExists(slot) } catch { throw .keychain(error) }
    }

    private func vault<T>(_ body: () throws(VaultError) -> T) throws(HomeBindingError) -> T {
        do { return try body() } catch { throw .vault(error) }
    }
}
