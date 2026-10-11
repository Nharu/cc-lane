import Foundation

// KeychainStore의 테스트 더블. 순수 in-memory dict라 결정적이고 spawn이 0이다.
// find -w의 hex-or-raw 와이어 동작과 stdin 라인 절단을 모델링해, write read-back-verify
// postcondition(프로토콜 계약)을 실-security 없이 검증할 수 있게 한다.
// 프로덕션 디코더·인코더·가드를 재사용해 관측 계약을 프로덕션 어댑터와 동형으로 유지한다.
internal actor InMemoryKeychain: KeychainStore, KeychainItemCreating {
    private var store: [KeychainSlot: [UInt8]]   // slot → find -w가 낼 와이어 바이트
    /// head-pop: 잠금 점검 1회가 원소 1개를 소비한다. 끝까지 진행한 경우의 연산별 소비량은
    /// `read` 1개, `write`·`createItem` 2개(자체 점검 + 내부 read-back), `probeLockStatus` 1개이며,
    /// 중간에 던지면 그 뒤의 소비는 일어나지 않는다.
    private var lockScript: [Bool]
    private let stdinCliff: Int?                  // 무장 시 이 길이를 넘는 -i 라인은 절단된다
    private let keychainPath: String
    /// 프로덕션이 `security`를 spawn했을 지점의 횟수. 끝까지 진행한 경우 연산별로
    /// `read` 1회, `write`·`createItem` 2회(store + read-back), `probeLockStatus` 0회이며,
    /// 중간에 던지면 그 지점까지만 센다(예: read-back에서 잠기면 write는 1회).
    private(set) var spawnCount = 0

    internal init(seed: [KeychainSlot: Data] = [:],
                  lockScript: [Bool] = [],
                  stdinCliff: Int? = nil,
                  keychainPath: String = "/inmemory/login.keychain-db") {
        self.store = seed.mapValues { SecurityCLIKeychain.wire(for: $0) }
        self.lockScript = lockScript
        self.stdinCliff = stdinCliff
        self.keychainPath = keychainPath
    }

    // MARK: - KeychainStore

    func read(_ slot: KeychainSlot) async throws(KeychainError) -> Data {
        guard let wire = store[slot] else { throw .entryMissing(slot: slot) }
        if popLocked() { throw .keychainLocked(keychain: KeychainRef(path: keychainPath)) }
        spawnCount += 1
        return try SecurityCLIKeychain.decodeHexOrRaw(Data(wire))
    }

    func write(_ blob: Data, to slot: KeychainSlot) async throws(KeychainError) {
        guard SecurityCLIKeychain.isValidService(slot.service) else {
            throw .serviceNameRejected(service: slot.service)
        }
        // 프로덕션의 왕복 가드를 그대로 미러링한다 — 없으면 더블만 빈 blob으로 저장값을 파괴하고
        // 커밋된 것처럼 분류되는 상태로 남아, 더블 대상 복구 로직이 그 버그 위에 만들어진다.
        guard SecurityCLIKeychain.roundTrips(blob) else {
            throw .blobRejected(slot: slot)
        }
        guard store[slot] != nil else { throw .entryMissing(slot: slot) }   // 라이브 슬롯 생성 금지
        if popLocked() { throw .keychainLocked(keychain: KeychainRef(path: keychainPath)) }
        spawnCount += 1
        store[slot] = transmit(blob, slot: slot)
        // read-back verify(postcondition) — 프로덕션과 동형으로 자신의 read()를 다시 태우고,
        // 그 실패는 같은 재태깅 규칙으로 write 쪽 에러가 되게 한다.
        let readBack: Data
        do {
            readBack = try await read(slot)
        } catch {
            throw SecurityCLIKeychain.retagReadBackError(error)
        }
        guard readBack == blob else { throw .writeVerifyMismatch(slot: slot) }
    }

    func createItem(_ blob: Data, at slot: KeychainSlot) async throws(KeychainError) {
        guard SecurityCLIKeychain.isValidService(slot.service) else {
            throw .serviceNameRejected(service: slot.service)
        }
        // 프로덕션과 같이 vault 값역 밖은 어떤 상태 변화보다 먼저 거부한다 — 라이브 슬롯 생성 금지.
        guard VaultSlotNaming.isVaultManaged(service: slot.service) else {
            throw .serviceNameRejected(service: slot.service)
        }
        guard SecurityCLIKeychain.roundTrips(blob) else {
            throw .blobRejected(slot: slot)
        }
        if popLocked() { throw .keychainLocked(keychain: KeychainRef(path: keychainPath)) }
        spawnCount += 1
        // 있는 항목은 덮어쓰지 않는다 — `-U` 없는 security 의 중복 실패를 그대로 미러링한다.
        guard store[slot] == nil else {
            throw .securityCommandFailed(op: .write, exitCode: SecurityCLIKeychain.itemDuplicateExit,
                                         stderr: "The specified item already exists in the keychain.")
        }
        store[slot] = transmit(blob, slot: slot)
        let readBack: Data
        do {
            readBack = try await read(slot)
        } catch {
            throw SecurityCLIKeychain.retagReadBackError(error)
        }
        guard readBack == blob else { throw .writeVerifyMismatch(slot: slot) }
    }

    func entryExists(_ slot: KeychainSlot) async throws(KeychainError) -> Bool {
        store[slot] != nil   // 속성만 조회 — 잠긴 상태에서도 답하며 spawn하지 않는다
    }

    func probeLockStatus(_ slot: KeychainSlot) async throws(KeychainError) -> KeychainLockStatus {
        guard store[slot] != nil else { throw .entryMissing(slot: slot) }
        return popLocked() ? .locked : .unlocked
    }

    func containingKeychain(_ slot: KeychainSlot) async throws(KeychainError) -> KeychainRef {
        guard store[slot] != nil else { throw .entryMissing(slot: slot) }
        return KeychainRef(path: keychainPath)   // 기본 keychain이 아닌 주입 경로
    }

    // MARK: - 와이어 모델

    private func popLocked() -> Bool {
        guard !lockScript.isEmpty else { return false }
        return lockScript.removeFirst()
    }

    // blob을 저장 와이어로 변환하고, 무장된 cliff를 넘는 라인은 절단해 저장 손상을 시뮬레이션한다.
    private func transmit(_ blob: Data, slot: KeychainSlot) -> [UInt8] {
        let wire = SecurityCLIKeychain.wire(for: blob)
        guard let cliff = stdinCliff else { return wire }
        // 프로덕션과 같은 빌더로 라인을 구성해 절단 지점이 실제 라인 길이를 따르게 한다.
        // 라우팅 판정 자체를 공유하지는 않는다 — 이 더블은 cliff를 넘으면 무조건 절단하고,
        // 프로덕션은 같은 조건에서 argv로 폴백해 절단을 피한다.
        let line = SecurityCLIKeychain.writeLine(account: slot.account, service: slot.service,
                                                 hex: SecurityCLIKeychain.hexEncode(blob),
                                                 keychainPath: keychainPath)
        if line.utf8.count <= cliff { return wire }
        // 라인이 절단되면 와이어의 마지막 요소를 잃는다 — hex면 홀수 니블이 되어 디코더가 raw로 떨어져 불일치한다.
        return Array(wire.dropLast())
    }
}
