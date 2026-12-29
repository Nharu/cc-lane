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
    /// `start` 가 레인에 든 계정을 알아내 기록의 홈 사용률을 그 계정의 행에서 얻는 금고 풀.
    let pool: any BorrowPoolSource
    /// 공유를 허용한 `start` 가 기증자 그룹의 임대를 분류하는 라우터 임대 표.
    let leases: any BorrowLeaseSource
    /// 공유를 허용한 `start` 가 공유를 시작하기 전에 확인하는 앱 차용 컨트롤러의 생존 신호.
    let controllerSignal: any BorrowControllerSignalSource
    /// `start` 가 지정 계정의 그룹을 거부하는 데 쓰고 `status` 가 싣는 살아 있는 런의 시각 고정 기록.
    let visualPins: any BorrowVisualPinSource
    /// `start` 의 제출 행과 제출 전 거절 행을 쓴다.
    let audit: any AuditLogWriting
    /// `enable`·`start` 의 위험 고지 동의(`borrow-enable`·`borrow-start`). 고지를 받았다는 기록이고 차용의 실행
    /// 시점 판정에는 쓰이지 않는다.
    let consent: any ConsentRecording
    /// 벽시계(epoch 초).
    let clock: @Sendable () -> Int64

    /// `start` 가 제출 전에 거절했을 때의 감사 사건 이름.
    static let startRefusedEvent = "borrow_start_refused"

    init(submitter: any BorrowSubmitting, records: any BorrowRecordStoring, flag: any BorrowSwitchControlling,
         inventory: any BorrowInventorySource, usage: any BorrowUsageSource, pool: any BorrowPoolSource,
         leases: any BorrowLeaseSource, controllerSignal: any BorrowControllerSignalSource,
         visualPins: any BorrowVisualPinSource, audit: any AuditLogWriting, consent: any ConsentRecording, clock: @escaping @Sendable () -> Int64) {
        self.submitter = submitter
        self.records = records
        self.flag = flag
        self.inventory = inventory
        self.usage = usage
        self.pool = pool
        self.leases = leases
        self.controllerSignal = controllerSignal
        self.visualPins = visualPins
        self.audit = audit
        self.consent = consent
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
        var out = [
            "단계: \(stage)",
            "기증자: \(status.donorID ?? "없음")",
            "시작: \(status.sinceEpoch.map(Self.timestamp) ?? "—")",
            "홈 리셋: \(reset ?? "—")",
            "플래그: \(status.enabled ? "켜짐" : "꺼짐")",
            "인터록: \(status.interlockOpen ? "열림" : "닫힘")",
        ]
        out += visualPinLines()
        if let line = stallLine() { out.append(line) }
        return BorrowCommandReport(exit: Code.success, out: out, err: [])
    }

    /// 살아 있는 시각 고정마다 한 줄, 런 id 사전순(같으면 계정 id 순). 고정이 없으면 줄이 없고, 표를 읽지 못하면
    /// 그 사실 한 줄이다.
    private func visualPinLines() -> [String] {
        guard let pins = visualPins.liveVisualPins() else { return ["시각 고정: 표를 읽지 못함"] }
        return pins.sorted { lhs, rhs in
            if lhs.runID != rhs.runID { return lhs.runID < rhs.runID }
            return lhs.account < rhs.account
        }.map { "시각 고정: \($0.account) — 런 \($0.runID)" }
    }

    /// 정체일 때만 덧붙는 줄. 분은 기록 시각에서만 계산한다.
    private func stallLine() -> String? {
        guard case .valid(let record) = records.read() else { return nil }
        let now = clock()
        guard BorrowRecovery.stalled(record, now: now) else { return nil }
        let minutes = (now - BorrowRecovery.stallBase(record)) / 60
        return "정체: \(record.phase.stageName) 에서 \(minutes)분째 진행되지 않아 다음 차용이 막혀 있다"
    }

    /// `<id>` 의 문제는 잠금 없이, 복구보다 먼저 사용법 오류로 끝낸다. 사용량의 문제는 플래그 확인 뒤 거부다.
    ///
    /// 공유를 허용하지 않으면 기증자는 경계 없이 옮김으로 나가, 살아 있는 임대 하나로 입장이 거부된다. 공유를
    /// 허용하면 기증자 그룹의 임대를 `지금 − leaseGrantMinAgeSeconds` 경계로 분류한다 — 임대가 없으면 옮김, 묵은
    /// `grant` 뿐이면 앱 차용 컨트롤러가 살아 있을 때만 그 보유자를 견디는 공유, 그 밖은 제출 없이 거부다. 공유의
    /// 점검과 전환은 앱 컨트롤러가 하므로, 컨트롤러가 없으면 공유를 시작하지 않는다.
    ///
    /// 지정 계정의 그룹이 살아 있는 런의 시각 고정 그룹이면, 고정 허용이 없을 때 공유 허용 여부와 무관하게
    /// `visual_pin` 으로 거부하고 그 그룹을 겨냥한 고정의 첫 런 id 를 거부 줄 다음 줄과 감사 행에 싣는다. 고정
    /// 허용이 있으면 거부하지 않고 그 런 id 를 쥔 채 공유 허용에 따른 판정과 제출로 이어 간다 — 그 뒤의 거절 행과
    /// 제출 행에 `pin_run_id` 로 싣고, 제출에 성공하면 표준 오류에 그 런을 알리는 줄을 하나 더한다. 고정 표를 읽을
    /// 수 없으면 거부하지 않는다.
    ///
    /// 제출하면 `borrow_submitted` 를, 제출 전에 거절하면 `borrow_start_refused` 를 행위자 `cli` 로 남긴다. 고정
    /// 허용이 있으면 두 행 모두 `allow_pinned` 를 싣는다. 사용법 오류는 행을 남기지 않는다.
    ///
    /// 사용법 검사 뒤, 복구 앞에서 `borrow-start` 고지 흐름을 거친다. 확인을 받지 못하면 아무 의도도 내지 않고
    /// 감사 행도 남기지 않은 채 `consent_required` 로 끝난다.
    package func start(_ id: String, allowShare: Bool = false, allowPinned: Bool = false,
                       input: ConfirmationInput = ConfirmationInput()) async -> BorrowCommandReport {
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
        if let refusal = consentGate(.borrowStart, input: input) { return refusal }
        let step = await recover()
        /// 고정 허용으로 넘은 고정의 첫 런. 이 뒤의 거절 행과 제출 행에 싣는다.
        var passedPinRun: String?
        func refuse(_ token: String, signal: String? = nil, pinLine: String? = nil) -> BorrowCommandReport {
            auditStartRefused(donor: account.id, allowShare: allowShare, allowPinned: allowPinned, token: token,
                              signal: signal, pinRun: pinLine ?? passedPinRun)
            let report = step.refused(token)
            var err = report.err
            if let signal { err.append(Self.controllerSignalLine(signal)) }
            if let pinLine { err.append(Self.visualPinLine(pinLine)) }
            return BorrowCommandReport(exit: report.exit, out: report.out, err: err)
        }
        // 복구 실패의 거부 줄은 복구가 이미 실었다.
        if let failure = step.failure {
            auditStartRefused(donor: account.id, allowShare: allowShare, allowPinned: allowPinned,
                              token: failure.token, signal: nil, pinRun: nil)
            return step.report(failure.exit)
        }
        guard flag.isEnabled() else { return refuse(Self.token(.borrowDisabled)) }
        guard let snapshot = usage.read().flatMap(BorrowUsageSnapshot.decode), snapshot.row(id: account.id) != nil
        else { return refuse(Self.token(.usageUnusable)) }
        if let pins = visualPins.liveVisualPins() {
            let group = BorrowPolicy.groupKey(orgHash: snapshot.row(id: account.id)?.orgHash, id: account.id)
            if BorrowPolicy.pinnedGroups(pins: pins, inventory: accounts, snapshot: snapshot).contains(group) {
                let run = BorrowPolicy.pinRuns(pins: pins, inventory: accounts, snapshot: snapshot, group: group).first
                guard allowPinned else { return refuse(Self.token(.visualPin), pinLine: run) }
                passedPinRun = run
            }
        }
        var laneConfigDir: String?
        if case .valid(let record) = records.read() { laneConfigDir = record.laneConfigDir }
        let laneRow = snapshot.laneRow(LaneOccupant(pool: pool.read(), lane: .cc), laneConfigDir: laneConfigDir)
        let now = clock()
        var donor = BorrowPolicy.donor(account, triggerWindow: .manual, snapshot: snapshot, laneRow: laneRow, now: now)
        if allowShare {
            let bound = now - BorrowPolicyConfig.leaseGrantMinAgeSeconds
            let group = BorrowController.group(of: account, usage: snapshot, inventory: accounts)
            switch leases.classify(group: group, toleratingGrantsWrittenBy: bound) {
            case .free:
                break
            case .agedGrants(let members):
                if let state = controllerSignal.signal(now: now).state {
                    return refuse(Self.token(.controllerUnavailable), signal: state)
                }
                donor = BorrowPolicy.donor(account, triggerWindow: .manual, snapshot: snapshot,
                                           laneRow: laneRow, now: now, toleratingGrantsWrittenBy: bound,
                                           toleratedGrantHolders: members, share: true)
            case .youngGrant:
                return refuse(Self.token(.leaseGrantYoung))
            case .liveWait:
                return refuse(Self.token(.leaseWait))
            case .runnerHeld:
                return refuse(Self.token(.leaseRunner))
            case .undecidable:
                return refuse(Self.token(.leaseTableUndecidable))
            }
        }
        let intent = MutationIntent.borrow(lane: .cc, donor: donor)
        let key = CoalescingKey.borrow(.cc)
        let outcome = await submit(intent, key: key)
        var fields = BorrowController.submittedFields(intent: intent, key: key, outcome: outcome)
        if allowPinned { fields["allow_pinned"] = .bool(true) }
        if let passedPinRun { fields["pin_run_id"] = .string(passedPinRun) }
        audit.append(event: BorrowController.Event.submitted, actor: .cli, fields: fields)
        let report = step.finish(outcome)
        guard let passedPinRun, report.exit == Code.success else { return report }
        return BorrowCommandReport(exit: report.exit, out: report.out,
                                   err: report.err + [Self.visualPinBorrowedLine(passedPinRun)])
    }

    /// `start` 의 제출 전 거절 행. 생존 신호가 사용 불가였을 때만 그 상태를 `controller_signal` 로, 시각 고정으로
    /// 거부했거나 고정 허용으로 고정을 넘었을 때만 그 고정의 런 id 를 `pin_run_id` 로, 고정 허용이 있을 때만
    /// `allow_pinned` 를 싣는다.
    private func auditStartRefused(donor id: String, allowShare: Bool, allowPinned: Bool, token: String,
                                   signal: String?, pinRun: String?) {
        var fields: [String: AuditValue] = [
            "donor": .string(id),
            "allow_share": .bool(allowShare),
            "reason": .string(token),
        ]
        if allowPinned { fields["allow_pinned"] = .bool(true) }
        if let signal { fields["controller_signal"] = .string(signal) }
        if let pinRun { fields["pin_run_id"] = .string(pinRun) }
        audit.append(event: Self.startRefusedEvent, actor: .cli, fields: fields)
    }

    /// `controller_unavailable` 거부 줄 다음에 붙는 생존 신호 상태 줄.
    static func controllerSignalLine(_ state: String) -> String {
        "cc-lane: 앱 차용 컨트롤러 생존 신호: \(state) — 공유는 앱 컨트롤러가 점검하고 끝내므로 앱이 돌 때만 시작한다"
    }

    /// `visual_pin` 거부 줄 다음에 붙는 고정 런 줄.
    static func visualPinLine(_ runID: String) -> String {
        "cc-lane: 시각 발행 고정: 런 \(runID) — 이 그룹을 빌리면 그 런의 발행 단계와 몫을 나눠 쓴다. 그래도 빌리려면 --allow-pinned 를 붙인다"
    }

    /// 고정 허용으로 고정 그룹을 빌려 제출에 성공했을 때 표준 오류에 더하는 줄.
    static func visualPinBorrowedLine(_ runID: String) -> String {
        "cc-lane: 시각 발행 고정 런 \(runID) 의 그룹을 빌렸다 — 고정 아닌 후보가 통과하면 앱 차용 컨트롤러가 옮긴다"
    }

    /// 플래그와 무관하게 `.unborrow` 를 낸다.
    package func returnBorrow() async -> BorrowCommandReport {
        let step = await recover()
        if let failure = step.failure { return step.report(failure.exit) }
        return step.finish(await submit(.unborrow(lane: .cc), key: .unborrow(.cc)))
    }

    /// `.migrate` 로 홈을 결합하고, 그 결과가 `.applied` 일 때만 플래그를 켠다. 기록이 `none` 이 아니면
    /// 조정자의 배제가 `.migrate` 를 거부하므로 플래그는 그대로다.
    ///
    /// 복구 앞에서 `borrow-enable` 고지 흐름을 거친다. 확인을 받으면 동의를 먼저 기록하고, 스위치는 그 뒤 기존
    /// 흐름이 쓴다 — 사이에 끊기거나 결합이 실패하면 동의만 남고 플래그는 그대로다.
    package func enable(input: ConfirmationInput = ConfirmationInput()) async -> BorrowCommandReport {
        if let refusal = consentGate(.borrowEnable, input: input) { return refusal }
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

    // MARK: 고지

    /// 위험 고지 흐름. 진행하면 `nil` 이고, 끝내야 하면 그 결과다. 이번에 확인을 받았으면 동의를 기록한 뒤
    /// 진행하며, 기록하지 못하면(`consent` 형태 오류 포함) 파일을 바꾸지 않은 채 거절 꼴로 끝난다.
    private func consentGate(_ id: RiskNoticeID, input: ConfirmationInput) -> BorrowCommandReport? {
        switch RiskConsentGate.decide(id, hasCurrent: { consent.hasCurrent(id) }, input: input) {
        case .alreadyConsented:
            return nil
        case .refused:
            return BorrowCommandReport(exit: Code.refused, out: [],
                                       err: [Self.refusalLine(RiskConsentGate.refusalToken)])
        case .accepted:
            do throws(FeatureConfigError) {
                try consent.record(id, at: Date(timeIntervalSince1970: TimeInterval(clock())))
            } catch {
                return BorrowCommandReport(exit: Code.refused, out: [], err: FeatureConfigRefusal.lines(error))
            }
            return nil
        }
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

    /// `intent`·`borrowed/settle`·`borrowed/convert`·`returning` 이 진행 중 단계다. 공유 중인
    /// `borrowed/shared` 는 정상 단계처럼 남는다 — 동기화와 전환은 앱 컨트롤러의 몫이다.
    static func needsRecovery(_ phase: BorrowPhase) -> Bool {
        switch phase {
        case .intent, .borrowed(.settle), .borrowed(.convert), .returning: return true
        case .none, .borrowed(.steady), .borrowed(.shared): return false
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
        case .shareGrantExpiring: return "share_grant_expiring"
        case .homeNotLoggedIn: return "home_not_logged_in"
        case .laneBoundElsewhere: return "lane_bound_elsewhere"
        case .leaseGrantYoung: return "lease_grant_young"
        case .leaseWait: return "lease_wait"
        case .leaseRunner: return "lease_runner"
        case .controllerUnavailable: return "controller_unavailable"
        case .visualPin: return "visual_pin"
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

    /// 셸의 두 XDG 값이 앱과 같은 차용 기록을 가리키는지 본다. 통과하면 `nil`, 아니면 환경 오류 줄과 처방.
    ///
    /// launchd 대조만으로는 모자란다. launchd 쪽 값을 바꾸면 앞으로 띄울 프로세스의 환경만 바뀌므로, 이미 떠 있는
    /// 앱은 시작할 때의 값을 그대로 갖는다. 그래서 launchd 값과 함께, 앱이 시작할 때 자기 환경에서 읽어 볼트에
    /// 남긴 값과도 대조한다. 앞의 것은 다음에 뜰 앱을, 뒤의 것은 지금 떠 있는 앱을 지킨다. 기록이 없거나 읽지
    /// 못하면 지금 앱이 어느 기록을 보는지 모르므로 거부한다.
    package static func environmentPreflight(stateHome: String?, configHome: String?,
                                             launchd: (String) -> LaunchdValue,
                                             app: BorrowAppEnvironmentRead) -> [String]? {
        let shell = [("XDG_STATE_HOME", stateHome), ("XDG_CONFIG_HOME", configHome)]
        for (name, value) in shell {
            if let lines = launchdMismatch(name: name, shell: value, launchd: launchd(name)) {
                return lines + [launchdPrescription]
            }
        }
        let recorded: BorrowAppEnvironment
        switch app {
        case .absent:
            return ["cc-lane: 환경 오류: 메뉴바 앱이 시작할 때 남긴 환경 기록이 없다 — 앱이 보는 차용 기록을 알 수 없다",
                    appPrescription]
        case .corrupt:
            return ["cc-lane: 환경 오류: 메뉴바 앱이 시작할 때 남긴 환경 기록을 읽지 못했다 — 앱이 보는 차용 기록을 알 수 없다",
                    appPrescription]
        case .valid(let value):
            recorded = value
        }
        for (name, value) in shell {
            let shellValue = nonEmpty(value)
            let appValue = name == "XDG_STATE_HOME" ? recorded.xdgStateHome : recorded.xdgConfigHome
            guard shellValue != appValue else { continue }
            return ["cc-lane: 환경 오류: 셸의 \(name) 이 메뉴바 앱이 시작할 때 받은 값과 다르다 — 앱과 다른 차용 기록을 보게 된다",
                    "셸: \(shellValue ?? "없음")", "앱: \(appValue ?? "없음")", appPrescription]
        }
        return nil
    }

    static let launchdPrescription =
        "셸에서 그 변수를 지우거나 launchd 쪽 값과 같게 둔 셸에서 다시 부른다. launchd 쪽 값을 바꾸면 이미 떠 있는 "
        + "메뉴바 앱은 시작할 때의 환경을 그대로 가지므로, 앱을 다시 띄우거나 다시 로그인해야 새 값을 본다."

    static let appPrescription =
        "메뉴바 앱을 다시 띄워 지금의 launchd 값으로 시작하게 한 뒤, 같은 값을 둔 셸에서 다시 부른다."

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

/// 메뉴바 앱이 시작할 때 자기 프로세스 환경에서 읽은 XDG 두 값.
///
/// 앱은 이 값으로 차용 기록·`usage.json`·인벤토리 경로를 한 번 정하고 끝날 때까지 바꾸지 않는다. 볼트는 계정
/// 홈에서 나와 XDG 와 무관하므로, 앱이 여기에 남긴 값을 CLI 가 자기 셸 값과 대조한다. 빈 값은 없음으로 둔다.
package struct BorrowAppEnvironment: Equatable, Sendable {
    package let xdgStateHome: String?
    package let xdgConfigHome: String?

    static let schema: Int64 = 1
    static let fileName = "borrow-app-environment.json"
    /// 판독 상한. 경로 두 개라 이보다 크면 손상이다.
    static let readLimit = 64 * 1024

    private enum Key {
        static let schema = "schema"
        static let xdgStateHome = "xdg_state_home"
        static let xdgConfigHome = "xdg_config_home"
    }

    package init(xdgStateHome: String?, xdgConfigHome: String?) {
        self.xdgStateHome = xdgStateHome.flatMap { $0.isEmpty ? nil : $0 }
        self.xdgConfigHome = xdgConfigHome.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// 볼트 루트 아래의 기록 파일.
    package static func file(vaultRoot: URL) -> URL {
        vaultRoot.appendingPathComponent(fileName)
    }

    /// 같은 디렉터리 임시 파일 → fsync → 권한 600 → rename.
    package func write(to url: URL) throws {
        var object = JSONObject()
        object.set(Key.schema, .mint(Self.schema))
        object.set(Key.xdgStateHome, xdgStateHome.map { .mint($0) } ?? .null)
        object.set(Key.xdgConfigHome, xdgConfigHome.map { .mint($0) } ?? .null)
        try StoreIO.writeAtomic(CanonJSON.encodeToData(.object(object), .pretty), to: url,
                                permissions: .ownerReadWrite, durability: .standard)
    }

    /// 없음·유효·손상의 셋으로 읽는다. 있는데 열지 못한 파일은 손상이다.
    package static func read(_ url: URL) -> BorrowAppEnvironmentRead {
        switch BoundedFileRead.read(url, limit: readLimit) {
        case .contents(let data):
            return decode(data)
        case .oversize:
            return .corrupt
        case .unavailable:
            return FileManager.default.fileExists(atPath: url.path) ? .corrupt : .absent
        }
    }

    static func decode(_ data: Data) -> BorrowAppEnvironmentRead {
        guard let parsed = try? CanonJSON.parse(data), case .object(let object) = parsed,
              case .present(.number(let schema)) = object.get(Key.schema), schema.int64Value == Self.schema,
              let stateHome = nullableString(object, Key.xdgStateHome),
              let configHome = nullableString(object, Key.xdgConfigHome)
        else { return .corrupt }
        return .valid(BorrowAppEnvironment(xdgStateHome: stateHome, xdgConfigHome: configHome))
    }

    /// 있어야 하고 `null` 이 허용되는 문자열 키. 바깥 `nil` 은 결손이나 형 불일치, 안쪽 `nil` 은 `null` 이다.
    private static func nullableString(_ object: JSONObject, _ key: String) -> String?? {
        guard case .present(let value) = object.get(key) else { return nil }
        if case .null = value { return .some(nil) }
        guard case .string(let text) = value else { return nil }
        return .some(text.value)
    }
}

/// 앱 환경 기록 판독의 결과. 셋이며 둘로 접지 않는다 — 손상을 없음으로 읽어도, 없음을 손상으로 읽어도 처방이
/// 틀린다.
package enum BorrowAppEnvironmentRead: Equatable, Sendable {
    case absent
    case valid(BorrowAppEnvironment)
    case corrupt
}
