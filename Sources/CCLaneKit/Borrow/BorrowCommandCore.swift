import Foundation

// `cc-lane borrow` 동사 다섯의 판단과 결과 사상. 조립은 `BorrowAssembly.swift` 의 CLI 팩토리가 하고, 실행 타깃은
// 인자를 풀어 이 코어를 부르고 돌려받은 줄을 쓰기만 한다.

// MARK: - 이음매

/// 정책 설정 파일의 차용 스위치 읽기와 쓰기. `enable`·`disable` 만 쓴다.
protocol BorrowSwitchControlling: BorrowSwitchSource {
    func setEnabled(_ enabled: Bool) throws(BorrowSwitchError)
}

extension BorrowSwitch: BorrowSwitchControlling {}

// MARK: - 결과

/// 동사 하나의 결과. 종료 코드와 표준 출력·표준 오류에 낼 줄이다.
///
/// 줄에는 계정 id 만 쓴다 — 설정 디렉터리, 조직 uuid, 로그인·이메일 값은 싣지 않는다.
package struct BorrowCommandReport: Equatable, Sendable {
    package let exit: Int32
    package let out: [String]
    package let err: [String]
}

/// `status` 가 읽은 값. 잠금·키체인·조정자 없이 파일만 읽어 만든다.
package struct BorrowStatus: Equatable, Sendable {
    package enum Stage: Equatable, Sendable {
        /// 기록이 없으면 `none` 이다.
        case phase(BorrowPhase)
        case corrupt
    }

    package let stage: Stage
    package let donorID: String?
    package let sinceEpoch: Int64?
    package let homeResetsAtEpoch: Int64?
    package let homeResetWindow: BorrowTriggerWindow?
    package let enabled: Bool
    package let interlockOpen: Bool
}

// MARK: - 코어

/// CLI 전용 조정자·차용 기록 판독기·차용 스위치·인벤토리 판독기(와 사용량 판독)를 묶는다.
///
/// 변형 동사 넷은 잠금 없이 읽은 기록이 진행 중 단계면 먼저 `.reconcileBorrow` 를 낸다. 그 복구가 잠금 경합으로
/// 예산 안에 끝나지 않으면 미뤘다고 알리고 자기 일을 이어 간다. 복구가 그 밖의 실패나 롤백으로 끝나면
/// `start`·`return`·`enable` 은 자기 의도를 내지 않고 그 결과로 끝나고, `disable` 만 플래그를 끈 뒤 그 결과를 낸다.
package struct BorrowCommandCore: Sendable {
    /// 종료 코드. 0 성공, 1 거부와 롤백(자동·요청), 2 사용법 오류, 3 슬롯 분쟁과 레인 드리프트, 4 상태 불명.
    package enum Code {
        package static let success: Int32 = 0
        package static let refused: Int32 = 1
        package static let usage: Int32 = 2
        package static let disputed: Int32 = 3
        package static let unknown: Int32 = 4
    }

    /// 성공이 아닌 결과의 토큰과 종료 코드.
    struct Failure: Equatable, Sendable {
        let token: String
        let exit: Int32
    }

    /// 스위치 쓰기 실패의 토큰. 결과 표 밖의 실패라 이 코어가 이름을 정한다.
    static let flagWriteFailed = "flag_write_failed"

    /// `disable` 이 진행 중 차용을 두고 내는 안내.
    static let returnGuidance = "진행 중인 차용은 평소 반환 조건을 따른다. 즉시 돌려받으려면 cc-lane borrow return 을 부른다."

    let submitter: any BorrowSubmitting
    let records: any BorrowRecordStoring
    let flag: any BorrowSwitchControlling
    let inventory: any BorrowInventorySource
    let usage: any BorrowUsageSource
    /// 벽시계(epoch 초).
    let clock: @Sendable () -> Int64

    init(submitter: any BorrowSubmitting, records: any BorrowRecordStoring, flag: any BorrowSwitchControlling,
         inventory: any BorrowInventorySource, usage: any BorrowUsageSource, clock: @escaping @Sendable () -> Int64) {
        self.submitter = submitter
        self.records = records
        self.flag = flag
        self.inventory = inventory
        self.usage = usage
        self.clock = clock
    }

    // MARK: 동사

    /// 기록·인벤토리·플래그를 잠금 없이 읽는다. 복구·대조·키체인 읽기를 하지 않는다.
    package func readStatus() -> BorrowStatus {
        let enabled = flag.isEnabled()
        let interlockOpen = BorrowInterlock.evaluate(enabled: enabled, inventory: inventory.accounts())
        switch records.read() {
        case .absent:
            return BorrowStatus(stage: .phase(.none), donorID: nil, sinceEpoch: nil, homeResetsAtEpoch: nil,
                                homeResetWindow: nil, enabled: enabled, interlockOpen: interlockOpen)
        case .corrupt:
            return BorrowStatus(stage: .corrupt, donorID: nil, sinceEpoch: nil, homeResetsAtEpoch: nil,
                                homeResetWindow: nil, enabled: enabled, interlockOpen: interlockOpen)
        case .valid(let record):
            let reset = record.phase == .none ? nil : BorrowTickReport.homeReset(record)
            return BorrowStatus(stage: .phase(record.phase), donorID: record.donor?.id,
                                sinceEpoch: record.phase == .none ? nil : record.sinceEpoch,
                                homeResetsAtEpoch: reset?.epoch, homeResetWindow: reset?.window,
                                enabled: enabled, interlockOpen: interlockOpen)
        }
    }

    package func status() -> BorrowCommandReport {
        let status = readStatus()
        let stage: String
        switch status.stage {
        case .phase(let phase): stage = phase.stageName
        case .corrupt: stage = "손상"
        }
        let reset = status.homeResetsAtEpoch.map { epoch in
            "\(Self.timestamp(epoch))" + (status.homeResetWindow.map { " (\($0.rawValue))" } ?? "")
        }
        return BorrowCommandReport(exit: Code.success, out: [
            "단계: \(stage)",
            "기증자: \(status.donorID ?? "없음")",
            "시작: \(status.sinceEpoch.map(Self.timestamp) ?? "—")",
            "홈 리셋: \(reset ?? "—")",
            "플래그: \(status.enabled ? "켜짐" : "꺼짐")",
            "인터록: \(status.interlockOpen ? "열림" : "닫힘")",
        ], err: [])
    }

    /// `<id>` 의 문제는 잠금 없이, 복구보다 먼저 사용법 오류로 끝낸다. 사용량의 문제는 플래그 확인 뒤 거부다.
    package func start(_ id: String) async -> BorrowCommandReport {
        guard id != LaneID.cc.rawValue else { return Self.usageError("cc 는 기증자가 될 수 없다") }
        guard let accounts = inventory.accounts() else {
            return Self.usageError("인벤토리를 읽지 못해 기증자를 확인할 수 없다")
        }
        guard let account = accounts.first(where: { $0.id == id }) else {
            return Self.usageError("인벤토리에 그 id 의 계정이 없다")
        }
        guard !account.interactiveReserved else {
            return Self.usageError("대화형 예약 계정은 기증자가 될 수 없다: \(account.id)")
        }
        let step = await recover()
        if let failure = step.failure { return step.report(failure.exit) }
        guard flag.isEnabled() else { return step.refused(Self.token(.borrowDisabled)) }
        guard let snapshot = usage.read().flatMap(BorrowUsageSnapshot.decode), snapshot.row(id: account.id) != nil
        else { return step.refused(Self.token(.usageUnusable)) }
        var laneConfigDir: String?
        if case .valid(let record) = records.read() { laneConfigDir = record.laneConfigDir }
        let donor = BorrowPolicy.donor(account, triggerWindow: .manual, snapshot: snapshot,
                                       laneConfigDir: laneConfigDir, now: clock())
        return step.finish(await submit(.borrow(lane: .cc, donor: donor), key: .borrow(.cc)))
    }

    /// 플래그와 무관하게 `.unborrow` 를 낸다.
    package func returnBorrow() async -> BorrowCommandReport {
        let step = await recover()
        if let failure = step.failure { return step.report(failure.exit) }
        return step.finish(await submit(.unborrow(lane: .cc), key: .unborrow(.cc)))
    }

    /// `.migrate` 로 홈을 결합하고, 그 결과가 `.applied` 일 때만 플래그를 켠다. 기록이 `none` 이 아니면
    /// 조정자의 배제가 `.migrate` 를 거부하므로 플래그는 그대로다.
    package func enable() async -> BorrowCommandReport {
        var step = await recover()
        if let failure = step.failure { return step.report(failure.exit) }
        let outcome = await submit(.migrate(lane: .cc), key: .migrate(.cc))
        if let failure = Self.failure(of: outcome) { return step.refused(failure.token, exit: failure.exit) }
        step.out += Self.describe(outcome)
        guard case .applied = outcome else {
            step.out.append("플래그: 그대로")
            return step.report(Code.success)
        }
        do {
            try flag.setEnabled(true)
        } catch {
            return step.refused(Self.flagWriteFailed)
        }
        step.out.append("플래그: 켜짐")
        return step.report(Code.success)
    }

    /// 플래그만 끈다. 반환 의도를 내지 않고, 기록이 `none` 이 아니면 `return` 을 안내한다.
    package func disable() async -> BorrowCommandReport {
        var step = await recover()
        var exit = step.failure?.exit ?? Code.success
        do {
            try flag.setEnabled(false)
            step.out.append("플래그: 꺼짐")
        } catch {
            step.err.append(Self.refusalLine(Self.flagWriteFailed))
            if step.failure == nil { exit = Code.refused }
        }
        if Self.holdsLane(records.read()) { step.out.append(Self.returnGuidance) }
        return step.report(exit)
    }

    // MARK: 복구

    /// 동사 하나가 모은 줄과 복구 실패.
    struct Step {
        var out: [String] = []
        var err: [String] = []
        var failure: Failure?

        func report(_ exit: Int32) -> BorrowCommandReport {
            BorrowCommandReport(exit: exit, out: out, err: err)
        }

        func refused(_ token: String, exit: Int32 = Code.refused) -> BorrowCommandReport {
            BorrowCommandReport(exit: exit, out: out, err: err + [BorrowCommandCore.refusalLine(token)])
        }

        /// 동사 자기 의도의 결과로 끝낸다.
        func finish(_ outcome: MutationOutcome) -> BorrowCommandReport {
            if let failure = BorrowCommandCore.failure(of: outcome) { return refused(failure.token, exit: failure.exit) }
            return BorrowCommandReport(exit: Code.success, out: out + BorrowCommandCore.describe(outcome), err: err)
        }
    }

    /// 진행 중 단계면 `.reconcileBorrow` 를 한 번 낸다.
    private func recover() async -> Step {
        guard case .valid(let record) = records.read(), Self.needsRecovery(record.phase) else { return Step() }
        let outcome = await submit(.reconcileBorrow(lane: .cc), key: .reconcileBorrow(.cc))
        if case .fault(.lockHeldByOtherProcess) = outcome {
            return Step(err: ["cc-lane: 단계 복구를 미뤘다: lock_busy"])
        }
        if let failure = Self.failure(of: outcome) {
            return Step(err: [Self.refusalLine(failure.token)], failure: failure)
        }
        return Step(out: Self.describe(outcome).map { "단계 복구: \($0)" })
    }

    /// `intent`·`borrowed/settle`·`returning` 이 진행 중 단계다.
    static func needsRecovery(_ phase: BorrowPhase) -> Bool {
        switch phase {
        case .intent, .borrowed(.settle), .returning: return true
        case .none, .borrowed(.steady): return false
        }
    }

    /// 기록이 레인을 쥐고 있는가. 손상도 쥔 것으로 본다.
    static func holdsLane(_ read: BorrowRecordRead) -> Bool {
        switch read {
        case .absent: return false
        case .corrupt: return true
        case .valid(let record): return record.phase != .none
        }
    }

    private func submit(_ intent: MutationIntent, key: CoalescingKey) async -> MutationOutcome {
        await submitter.submit(MutationRequest(intent: intent, precondition: .none, actor: .cli, coalescingKey: key))
    }

    // MARK: 결과 사상

    /// 성공이면 `nil`. 모든 사례를 기본 갈래 없이 덮는다 — 새 사례가 생기면 여기서 컴파일이 실패한다.
    static func failure(of outcome: MutationOutcome) -> Failure? {
        switch outcome {
        case .applied, .refreshed, .droppedPreconditionMismatch, .borrowTransitioned:
            return nil
        case .autoRolledBack:
            return Failure(token: "auto_rolled_back", exit: Code.refused)
        case .rolledBack:
            return Failure(token: "rolled_back", exit: Code.refused)
        case .fault(let fault):
            return failure(of: fault)
        }
    }

    static func failure(of fault: MutationFault) -> Failure {
        switch fault {
        case .rollbackRefusedLaneDrifted:
            return Failure(token: "lane_drifted", exit: Code.disputed)
        case .borrowSlotDisputed:
            return Failure(token: "slot_disputed", exit: Code.disputed)
        case .rollbackFailedStateUnknown, .unreapableChildLockRetained:
            return Failure(token: "state_unknown", exit: Code.unknown)
        case .lockHeldByOtherProcess, .lockHeldByStuckHolder:
            return Failure(token: "lock_busy", exit: Code.refused)
        case .laneLockUnavailable:
            return Failure(token: "lane_lock_unavailable", exit: Code.refused)
        case .laneHeldByBorrow:
            return Failure(token: "lane_held_by_borrow", exit: Code.refused)
        case .borrowRefused(let refusal):
            return Failure(token: token(refusal), exit: Code.refused)
        case .keychainLocked:
            return Failure(token: "keychain_locked", exit: Code.refused)
        case .configCorrupt:
            return Failure(token: "config_corrupt", exit: Code.refused)
        case .store:
            return Failure(token: "store", exit: Code.refused)
        case .borrowStepFailed:
            return Failure(token: "borrow_step_failed", exit: Code.refused)
        case .refreshFailed:
            return Failure(token: "refresh_failed", exit: Code.refused)
        }
    }

    static func token(_ refusal: BorrowRefusal) -> String {
        switch refusal {
        case .wiringAbsent: return "wiring_absent"
        case .recordBusy: return "record_busy"
        case .recordCorrupt: return "record_corrupt"
        case .recordWriteFailed: return "record_write_failed"
        case .usageUnusable: return "usage_unusable"
        case .donorGroupUnknown: return "donor_group_unknown"
        case .admitRefused: return "admit_refused"
        case .leaseTableUndecidable: return "lease_table_undecidable"
        case .borrowDisabled: return "borrow_disabled"
        case .homeNotReserved: return "home_not_reserved"
        case .laneUnbound: return "lane_unbound"
        case .donorIneligible: return "donor_ineligible"
        case .keychainAccessDenied: return "keychain_access_denied"
        case .outgoingTokenExpiring: return "outgoing_token_expiring"
        case .homeNotLoggedIn: return "home_not_logged_in"
        case .laneBoundElsewhere: return "lane_bound_elsewhere"
        }
    }

    /// 성공 결과의 줄. 실패 결과는 줄이 없다 — 그 토큰은 거부 줄이 낸다.
    static func describe(_ outcome: MutationOutcome) -> [String] {
        switch outcome {
        case .borrowTransitioned(let transition):
            let donor = transition.donorID.map { " (기증자 \($0))" } ?? ""
            return ["\(transition.before.stageName) → \(transition.after.stageName)\(donor)"]
        case .applied(let binding):
            return ["홈 결합: \(binding.lane.rawValue) → \(binding.slug)"]
        case .refreshed, .droppedPreconditionMismatch:
            return ["할 일 없음"]
        case .autoRolledBack, .rolledBack, .fault:
            return []
        }
    }

    static func refusalLine(_ token: String) -> String { "cc-lane: 거부: \(token)" }

    // MARK: 환경 대조

    /// launchd 사용자 문맥에서 읽은 환경 값 하나. 읽은 원문이거나, 읽지 못한 사유다.
    package enum LaunchdValue: Equatable, Sendable {
        case value(String)
        case failed(String)
    }

    /// 셸의 환경 값이 launchd 사용자 문맥의 값과 같은지 본다. 같으면 `nil`, 다르거나 읽지 못했으면 환경 오류 줄.
    ///
    /// 앱은 launchd 가 띄우므로 그 문맥의 `XDG_STATE_HOME`·`XDG_CONFIG_HOME` 으로 차용 기록·`usage.json`·인벤토리
    /// 경로를 만든다. 볼트·레인 잠금·풀·키체인은 계정 홈에서 나와 양쪽이 함께 쓴다. 셸 값이 다르면 CLI 와 앱이
    /// 한 차용에 대해 서로 다른 기록을 갖게 되고, 나중에 반환하는 쪽이 이미 홈으로 돌아온 라이브 grant 를 기증자
    /// 슬롯에 써 넣는다. 그래서 CLI 는 이 대조가 통과해야만 무엇이든 읽거나 쓴다. 빈 값과 없음은 같은 것으로
    /// 보고, launchd 원문의 끝 줄바꿈은 뗀다.
    package static func launchdMismatch(name: String, shell: String?, launchd: LaunchdValue) -> [String]? {
        let shellValue = nonEmpty(shell)
        switch launchd {
        case .failed(let reason):
            return ["cc-lane: 환경 오류: launchd 사용자 문맥의 \(name) 을 읽지 못했다 — \(reason)",
                    "셸: \(shellValue ?? "없음")"]
        case .value(let raw):
            var trimmed = Substring(raw)
            while trimmed.hasSuffix("\n") { trimmed = trimmed.dropLast() }
            let launchdValue = nonEmpty(String(trimmed))
            guard launchdValue != shellValue else { return nil }
            return ["cc-lane: 환경 오류: 셸의 \(name) 이 launchd 사용자 문맥의 값과 다르다 — 앱과 다른 차용 기록을 보게 된다",
                    "셸: \(shellValue ?? "없음")", "launchd: \(launchdValue ?? "없음")"]
        }
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    private static func usageError(_ reason: String) -> BorrowCommandReport {
        BorrowCommandReport(exit: Code.usage, out: [], err: ["cc-lane: borrow start: \(reason)"])
    }

    /// 사람이 읽는 UTC 시각.
    static func timestamp(_ epoch: Int64) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter.string(from: Date(timeIntervalSince1970: TimeInterval(epoch)))
    }
}
