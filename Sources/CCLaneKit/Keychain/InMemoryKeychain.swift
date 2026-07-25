import Foundation

// KeychainStore의 테스트 더블. 순수 in-memory dict라 결정적이고 spawn이 0이다.
// find -w의 hex-or-raw 와이어 동작과 stdin 라인 절단을 모델링해, write read-back-verify
// postcondition(프로토콜 계약)을 실-security 없이 검증할 수 있게 한다.
// 프로덕션 디코더·인코더·가드를 재사용해 관측 계약을 프로덕션 어댑터와 동형으로 유지한다.
internal actor InMemoryKeychain: KeychainStore {
    internal enum WireForm { case raw, hex }

    private var store: [KeychainSlot: [UInt8]]   // slot → find -w가 낼 와이어 바이트
    private var lockScript: [Bool]               // head-pop: 각 잠금 점검이 소비하는 잠김 여부
    private let stdinCliff: Int?                  // 무장 시 이 길이를 넘는 -i 라인은 절단된다
    private let keychainPath: String
    private(set) var spawnCount = 0

    internal init(seed: [KeychainSlot: Data] = [:],
                  lockScript: [Bool] = [],
                  stdinCliff: Int? = nil,
                  keychainPath: String = "/inmemory/login.keychain-db") {
        self.store = seed.mapValues { InMemoryKeychain.wire(for: $0) }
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
        let wire = InMemoryKeychain.wire(for: blob)
        guard let cliff = stdinCliff else { return wire }
        // 프로덕션 라우팅과 같은 빌더로 라인을 구성해야 절단 시뮬레이션이 실제 경계와 어긋나지 않는다.
        let line = SecurityCLIKeychain.writeLine(account: slot.account, service: slot.service,
                                                 hex: SecurityCLIKeychain.hexEncode(blob),
                                                 keychainPath: keychainPath)
        if line.utf8.count <= cliff { return wire }
        // 라인이 절단되면 와이어의 마지막 요소를 잃는다 — hex면 홀수 니블이 되어 디코더가 raw로 떨어져 불일치한다.
        return Array(wire.dropLast())
    }

    // 전부 출력 가능 ASCII(0x20–0x7E)면 raw, 아니면 hex — find -w의 관측 동작.
    internal static func wireForm(for data: Data) -> WireForm {
        let allPrintable = !data.isEmpty && data.allSatisfy { $0 >= 0x20 && $0 <= 0x7E }
        return allPrintable ? .raw : .hex
    }

    internal static func wire(for data: Data) -> [UInt8] {
        switch wireForm(for: data) {
        case .raw: return [UInt8](data)
        case .hex: return Array(SecurityCLIKeychain.hexEncode(data).utf8)
        }
    }
}
