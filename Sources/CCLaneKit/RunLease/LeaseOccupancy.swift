import Foundation

/// 계정마다 지금 그 계정을 쓰고 있는 임대의 수.
///
/// 라우터 임대 표의 산 `grant` 와 실행 임대 표의 산 임대를 기록의 계정 id 로 더한다. 라우터의 `wait`(대기
/// 예약)과 죽은 임대는 세지 않는다. 두 표 중 하나라도 판정할 수 없으면 수를 내지 않는다 — 모자란 수를
/// 보여 주면 쓰이고 있는 계정이 한가해 보인다. 커널에 직접 묻고 자식 프로세스를 띄우지 않는다.
package struct LeaseOccupancy: Sendable {
    private let inventory: InventoryEnvironment
    private let probe: any ProcessProbing
    private let bootEpoch: @Sendable () -> Int64?

    package init(inventory: InventoryEnvironment) {
        self.init(inventory: inventory, probe: SystemProcessProbe(), bootEpoch: { BootClock.epochSecond() })
    }

    init(inventory: InventoryEnvironment, probe: any ProcessProbing, bootEpoch: @escaping @Sendable () -> Int64?) {
        self.inventory = inventory
        self.probe = probe
        self.bootEpoch = bootEpoch
    }

    /// 계정 id 에서 산 임대 수로. 산 임대가 없는 계정은 키가 없다. 판정할 수 없으면 `nil`.
    package func counts() -> [String: Int]? {
        let router = RouterLeaseTable(leasesDirectory: inventory.leasesDirectory, probe: probe, bootEpoch: bootEpoch)
        guard case .table(let routerLeases) = router.read() else { return nil }
        let runner = RunnerLeaseTable(directory: inventory.runnerLeasesDirectory, probe: probe, bootEpoch: bootEpoch)
        guard let runnerLeases = runner.liveLeases() else { return nil }
        var counts: [String: Int] = [:]
        for lease in routerLeases where lease.kind == "grant" && RouterLeaseTable.isLive(lease, probe: probe) {
            counts[lease.account, default: 0] += 1
        }
        for lease in runnerLeases {
            counts[lease.account, default: 0] += 1
        }
        return counts
    }
}
