import Foundation

/// 홈 슬러그 파일의 판독. 셋이며 둘로 접지 않는다.
enum HomeAdoptionRead: Equatable, Sendable {
    case absent
    case valid(AccountSlug)
    /// 있으나 읽을 수 없거나 계약에 맞지 않는다. 재구성은 이것을 홈 없음과 같이 「재료 없음」으로 받는다.
    case corrupt
}

/// 기록과 풀 바인딩의 쌍 판정.
enum BorrowPairing: Equatable, Sendable {
    /// 기록이 차용 중이거나, 기록이 없거나 `none` 이고 레인 바인딩이 풀 계정을 가리킨다(또는 바인딩이 없다).
    case consistent
    /// 기록이 없거나 `none` 인데 레인 바인딩이 풀 밖 슬러그를 가리킨다. 차용에서 온 바인딩만 그렇다 —
    /// 리바인드는 풀 계정만 대상으로 받는다.
    case orphanBorrowBinding(slug: String)
    case corrupt
}

/// 기록 재구성의 결과. 분쟁이면 아무것도 쓰지 않는다.
enum BorrowReconstruction: Equatable, Sendable {
    case record(BorrowRecord)
    case dispute(BorrowDisputeReport)
}

/// adopt-home: 차용의 홈 슬러그를 볼트의 작은 파일에 영속하고, 기록이 사라진 차용 바인딩을 만나면 그
/// 파일로 기록을 다시 만든다.
///
/// 풀 파일은 인코더가 세 키만 쓰고 스키마 불일치를 거부하므로 홈을 거기에 싣지 않는다.
struct HomeAdoption: Sendable {
    static let schema = "cc-lane-borrow-home v1"
    /// 판독 상한. 슬러그 하나를 담는 파일이라 넉넉하다. 넘으면 손상이다.
    static let readLimit = 4 * 1024

    enum Key {
        static let schema = "schema"
        static let home = "home"
    }

    let layout: VaultLayout

    var file: URL { layout.homeAdoptionFile }

    /// 볼트의 원자 쓰기로 권한 600 파일을 쓴다.
    func adopt(home: AccountSlug) throws(VaultError) {
        var object = JSONObject()
        object.set(Key.schema, .mint(Self.schema))
        object.set(Key.home, .mint(home.rawValue))
        try VaultFileIO.writeAtomically(CanonJSON.encodeToData(.object(object), .pretty), to: file)
    }

    func read() -> HomeAdoptionRead {
        switch BoundedFileRead.read(file, limit: Self.readLimit) {
        case .contents(let data):
            return Self.decode(data)
        case .oversize:
            return .corrupt
        case .unavailable:
            // 있는데 못 연 파일을 부재로 읽지 않는다.
            return FileManager.default.fileExists(atPath: file.path) ? .corrupt : .absent
        }
    }

    static func decode(_ data: Data) -> HomeAdoptionRead {
        guard case .object(let object)? = try? CanonJSON.parse(data),
              case .present(.string(let schema)) = object.get(Key.schema), schema.value == Self.schema,
              case .present(.string(let home)) = object.get(Key.home),
              let slug = AccountSlug(home.value)
        else { return .corrupt }
        return .valid(slug)
    }

    // MARK: 쌍 판정

    static func pairing(record: BorrowRecordRead, pool: PoolFile, lane: LaneID) -> BorrowPairing {
        switch record {
        case .corrupt:
            return .corrupt
        case .valid(let held) where held.phase != .none:
            return .consistent
        case .absent, .valid:
            break
        }
        guard let binding = pool.bindings.first(where: { $0.lane == lane.rawValue }) else { return .consistent }
        if pool.accounts.contains(where: { $0.slug == binding.slug }) { return .consistent }
        return .orphanBorrowBinding(slug: binding.slug)
    }

    // MARK: 기록 재구성

    /// 고아 차용 바인딩에서 `borrowed/steady` 기록을 다시 만든다. 재료 하나라도 없으면 분쟁이고 쓰지 않는다.
    ///
    /// 기증자는 바인딩 슬러그, 그 디렉터리는 같은 id 의 인벤토리 계정, 그룹은 지금 다시 만든 목록, 홈은
    /// adopt-home 파일이다. 차용 시점의 트리거·홈 창은 남아 있지 않으므로 `manual` 과 모름으로 둔다.
    static func reconstruct(lane: LaneID, donorSlug: String, laneConfigDir: String, adoption: HomeAdoptionRead,
                            inventory: [InventoryAccount], usage: QuotaGroupMap.UsageInput,
                            identity: (String) -> OrgHash?, now: Int64, nonce: String)
        -> BorrowReconstruction {
        let dispute = BorrowDisputeReport(lane: lane, phase: .none, slot: .lane)
        guard case .valid(let home) = adoption,
              let account = inventory.first(where: { $0.id == donorSlug })
        else { return .dispute(dispute) }
        let group: [BorrowGroupMember]
        switch QuotaGroupMap.build(donor: BorrowGroupMember(id: account.id, configDir: account.configDir),
                                   usage: usage, inventory: inventory, identity: identity) {
        case .failure: return .dispute(dispute)
        case .success(let members): group = members
        }
        return .record(BorrowRecord(
            phase: .borrowed(.steady), laneConfigDir: laneConfigDir,
            donor: BorrowRecordDonor(id: account.id, configDir: account.configDir, group: group),
            triggerWindow: .manual, homeWindows: .unknown, home: home.rawValue,
            sinceEpoch: now, nonce: nonce, writtenAtEpoch: now, notBeforeEpoch: nil, attempt: 0))
    }
}
