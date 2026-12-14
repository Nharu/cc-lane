import Foundation
import CCLaneKit

/// 틱이 보는 keychain 잠금 상태.
enum KeychainLockDisplay: String, Equatable, Sendable {
    case unlocked
    case locked
    /// 탐침할 계정 슬롯이 하나도 없다(아직 파킹된 계정이 없다).
    case noSlot = "no_slot"
    /// 탐침이 실패했다. 잠겨 있지 않다고 가정하지 않는다.
    case unknown
}

/// 틱 한 번의 결과.
struct TickResult: Equatable, Sendable {
    let usage: UsageSnapshot
    let keychain: KeychainLockDisplay
    /// 리셋권 기록 판독. 기록 경로를 풀지 못해 읽지 않았으면 `nil`.
    var resetPasses: ResetPassRead? = nil
    /// 이 기기에 cc-cmds 상태가 있는지의 판정. 표시에만 쓴다. 운영에서 이 값을 만드는 곳은 ``TickWork/run`` 하나다.
    var ccCmds: CCCmdsPresence = .present
    /// 인벤토리 계정 id 에서 산 라우터 `grant` 와 산 실행 임대의 합으로. 두 임대 표 중 하나라도 판정할 수 없거나 인벤토리
    /// 환경을 받지 않았으면 `nil` 이다.
    var occupancy: [String: Int]? = nil
    /// 인벤토리 계정 목록. 계정 집합에 더하고 카드의 역할을 정한다. 인벤토리 환경을 받지 않았거나 파일을 읽거나
    /// 해석하지 못했으면 `nil` 이다.
    var inventoryAccounts: [InventoryAccount]? = nil
}

/// 틱 한 번의 일. **API 호출 0, 자식 프로세스 0** — 사용량 파일과 리셋권 기록을 읽고, 인벤토리 파일을 잠금 없이 읽고,
/// cc-cmds 상태 디렉터리를 `lstat` 한 번으로 보고, 두 임대 표를 커널 생존 판정(`kill`/`sysctl`)으로 세고, keychain
/// 잠금 상태를 프롬프트 없이 in-process 로 묻는 것이 전부다.
///
/// 자격증명 바이트는 만지지 않는다. 받는 keychain 은 잠금 탐침 타입이라 부를 수 있는 것이 탐침
/// 하나뿐이고, 그 탐침은 속성만 조회하며 시크릿을 복호화하지 않는다.
struct TickWork: Sendable {
    let reader: UsageSnapshotReader
    let keychain: any KeychainLockProbe
    /// 계정 슬롯의 account 속성.
    let keychainAccount: String
    /// 리셋권 기록 파일. `nil` 이면 읽지 않는다.
    let resetPassFile: URL?
    /// cc-cmds 상태 디렉터리. `nil` 이면 경로를 풀지 못한 것이고 판정은 있음이다.
    let ccCmdsStateDirectory: URL?
    /// 인벤토리 환경. `nil` 이면 임대 표를 읽지 않고 점유가 `nil` 이다.
    var inventory: InventoryEnvironment? = nil

    /// `knownSlugs` 는 직전까지 알려진 계정(config 우선순위 등)이다. 이번 판독의 계정과 합쳐 탐침한다.
    func run(knownSlugs: Set<String>, now: Date) async -> TickResult {
        let usage = reader.read(now: now)
        let slugs = usage.accountIDs.union(knownSlugs).sorted()
        // 잠금 없이 읽는다 — 쓰기는 원자 교체라 반쯤 쓴 파일을 보지 않는다.
        let resetPasses = resetPassFile.map { ResetPassStore(file: $0).read() }
        // 틱마다 다시 본다 — cc-cmds 가 상태 디렉터리를 만들거나 지우면 다음 틱에 따라간다.
        let ccCmds = ccCmdsStateDirectory.map { CCCmdsPresence.probe(stateDirectory: $0) } ?? .present
        // 틱마다 다시 센다 — 임대가 생기거나 보유 프로세스가 죽으면 다음 틱에 따라간다.
        let occupancy = inventory.flatMap { LeaseOccupancy(inventory: $0).counts() }
        // 틱마다 다시 읽는다 — 등록한 계정이 첫 발행 전에도 다음 틱에 카드로 보이고, 무인 상태 변경이 다음 틱에
        // 카드 역할로 따라간다.
        let inventoryAccounts = Self.inventoryAccounts(inventory)
        return TickResult(usage: usage, keychain: await probe(slugs: slugs), resetPasses: resetPasses, ccCmds: ccCmds,
                          occupancy: occupancy, inventoryAccounts: inventoryAccounts)
    }

    /// 인벤토리 계정 목록. 잠금 없이 읽는다 — 쓰기는 원자 교체라 반쯤 쓴 파일을 보지 않는다. 환경이 `nil` 이거나 파일을
    /// 읽거나 해석하지 못했으면 `nil` 이고, 파일이 없으면 빈 목록이다.
    static func inventoryAccounts(_ environment: InventoryEnvironment?) -> [InventoryAccount]? {
        guard let environment else { return nil }
        return try? AccountLifecycle(environment: environment).list().accounts
    }

    /// 계정 슬롯은 모두 같은 keychain 파일에 있으므로 확정 답 하나로 충분하다. 슬롯이 없는 계정은
    /// 건너뛰고, 탐침이 실패한 계정은 기억해 두었다가 확정 답이 끝내 없으면 unknown 으로 보고한다.
    func probe(slugs: [String]) async -> KeychainLockDisplay {
        var sawFailure = false
        for slug in slugs {
            guard let slot = KeychainStores.accountSlot(slug: slug, account: keychainAccount) else { continue }
            do {
                switch try await keychain.probeLockStatus(slot) {
                case .locked: return .locked
                case .unlocked: return .unlocked
                }
            } catch KeychainError.entryMissing {
                continue
            } catch {
                sawFailure = true
            }
        }
        return sawFailure ? .unknown : .noSlot
    }
}
