import Foundation

/// `intent/admit` 한 단계 — 기록 재판독, 그룹 구성, 기록 쓰기, 임대 판정, 거부 시 철회.
///
/// 호출자가 레인 잠금을 쥔 채 부른다. 키체인을 읽지 않고 자식을 띄우지 않으며 flock 도 발행도 하지
/// 않는다. 그래서 이 단계의 모든 거부는 첫 키체인 쓰기 전의 타입 있는 거부다.
///
/// **순서가 계약이다.** 기록을 rename 으로 먼저 쓰고 임대 표를 그 **뒤에** 새로 읽는다. 라우터는 임대를
/// 쓴 뒤 기록을 다시 읽으므로, 두 쪽이 모두 「쓰고 나서 읽는다」 를 지키면 어느 교차에서도 적어도
/// 한쪽이 다른 쪽을 본다. 판독을 쓰기 앞으로 옮기면 그 사이에 들어온 임대를 둘 다 못 본다.
struct BorrowAdmission {
    let store: any BorrowRecordStoring
    let leases: RouterLeaseTable
    let usageFile: URL
    /// 벽시계 epoch 초. 기록 시각은 프로세스와 재부팅을 넘어 비교되므로 단조 시계가 아니다.
    let now: @Sendable () -> Int64
    let nonce: @Sendable () -> String
    /// 계정 디렉터리의 조직 해시.
    let identity: @Sendable (String) -> OrgHash?
    /// 기록 rename 직후, 임대 판독 직전에 부른다. 시험이 이 틈에 임대를 끼워 넣는다.
    let afterRename: @Sendable () -> Void

    init(store: any BorrowRecordStoring, leases: RouterLeaseTable, usageFile: URL,
         now: @escaping @Sendable () -> Int64, nonce: @escaping @Sendable () -> String,
         identity: @escaping @Sendable (String) -> OrgHash? = { AccountIdentity.read(configDir: $0).orgHash },
         afterRename: @escaping @Sendable () -> Void = {}) {
        self.store = store
        self.leases = leases
        self.usageFile = usageFile
        self.now = now
        self.nonce = nonce
        self.identity = identity
        self.afterRename = afterRename
    }

    /// 성공이면 쓴 `intent/admit` 기록을 돌려준다.
    func admit(laneConfigDir: String, home: String, donor: BorrowDonor,
               inventory: [InventoryAccount]) -> Result<BorrowRecord, BorrowRefusal> {
        switch store.read() {
        case .corrupt:
            return .failure(.recordCorrupt)
        case .valid(let record) where record.phase != .none:
            return .failure(.recordBusy)
        case .absent, .valid:
            break
        }

        let group: [BorrowGroupMember]
        switch QuotaGroupMap.build(donor: BorrowGroupMember(id: donor.id, configDir: donor.configDir),
                                   usage: QuotaGroupMap.readUsage(at: usageFile),
                                   inventory: inventory, identity: identity) {
        case .failure(let refusal): return .failure(refusal)
        case .success(let members): group = members
        }

        let at = now()
        let record = BorrowRecord(
            phase: .intent(.admit), laneConfigDir: laneConfigDir,
            donor: BorrowRecordDonor(id: donor.id, configDir: donor.configDir, group: group),
            triggerWindow: donor.triggerWindow, homeWindows: donor.homeWindows, home: home,
            sinceEpoch: at, nonce: nonce(), writtenAtEpoch: at, notBeforeEpoch: nil, attempt: 0, share: donor.share,
            homeFiveHourUnlimited: donor.homeFiveHourUnlimited)
        do { try store.write(record) } catch { return .failure(.recordWriteFailed) }
        afterRename()

        // 판정은 메모리의 `group` 이 아니라 방금 쓴 기록의 목록으로 한다 — 라우터가 읽는 것이 그 목록이다.
        // 2단 기증자는 틱 시작 경계보다 먼저 쓰였고 센서스가 idle 로 확인한 구성원이 쥔 `grant` 만 견딘다.
        // 공유 단 기증자는 같은 경계로 분류 때 본 보유자가 쥔 `grant` 만 견딘다.
        // 경계는 틱 시작에 고정됐으므로 입장이 늦을수록 판정은 엄격해질 뿐이다.
        let verdict = leases.admit(group: record.donor?.group ?? [],
                                   toleratingGrantsWrittenBy: donor.toleratedGrantsWrittenBy,
                                   heldBy: donor.toleratedGrantHolders)
        let refusal: BorrowRefusal
        switch verdict {
        case .allow:
            return .success(record)
        case .refusedLiveLease:
            refusal = .admitRefused
        case .refusedUndecidable:
            refusal = .leaseTableUndecidable
        }
        // 철회가 실패해 `intent/admit` 이 남아도 키체인은 손대지 않았으므로, 다음 진행이 그 단계를
        // 보고 `none` 으로 되돌린다.
        do { try store.write(record.revertedToNone(at: now())) } catch { return .failure(.recordWriteFailed) }
        return .failure(refusal)
    }
}
