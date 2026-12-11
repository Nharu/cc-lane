import Foundation

/// 차용을 일으킨 창. 닫힌 열거다 — 기록에서 이 넷 밖의 값을 만나면 손상으로 읽는다.
package enum BorrowTriggerWindow: String, CaseIterable, Sendable {
    case fiveHour = "five_hour"
    case sevenDay = "seven_day"
    case rejected
    case manual
}

/// 홈 계정 창 하나의 관측. 둘 다 모를 수 있다 — 라우터의 발행이 아직 그 창을 보지 못했을 때다.
package struct BorrowWindowReading: Sendable, Equatable {
    /// 만분율 정수.
    package let utilizationBP: Int64?
    /// 초 단위 epoch.
    package let resetsAtEpoch: Int64?

    package init(utilizationBP: Int64?, resetsAtEpoch: Int64?) {
        self.utilizationBP = utilizationBP
        self.resetsAtEpoch = resetsAtEpoch
    }

    package static let unknown = BorrowWindowReading(utilizationBP: nil, resetsAtEpoch: nil)
}

/// 차용 시점의 홈 창 둘. 반환 판단이 이 값과 새 관측을 견준다.
package struct BorrowHomeWindows: Sendable, Equatable {
    package let fiveHour: BorrowWindowReading
    package let sevenDay: BorrowWindowReading

    package init(fiveHour: BorrowWindowReading, sevenDay: BorrowWindowReading) {
        self.fiveHour = fiveHour
        self.sevenDay = sevenDay
    }

    package static let unknown = BorrowHomeWindows(fiveHour: .unknown, sevenDay: .unknown)
}

/// `.borrow(lane:donor:)` 의 인자.
///
/// 트리거 창과 홈 창은 기증자의 속성이 아니지만 여기에 싣는다. 의도의 모양이 `(lane:donor:)` 로
/// 정해져 있고, 기록의 `intent` 가 담을 그 두 값을 호출자가 넘길 자리가 이 형 말고 없기 때문이다.
package struct BorrowDonor: Sendable, Equatable {
    /// 인벤토리 계정 id.
    package let id: String
    /// **축자 디렉터리.** 정규화하지 않는다 — 인벤토리의 `config_dir` 와 같은 이유다.
    package let configDir: String
    package let triggerWindow: BorrowTriggerWindow
    package let homeWindows: BorrowHomeWindows
    /// 2단·공유 단 기증자와 공유를 허용한 수동 경로의 허용 경계(epoch 초, 시작 시각 − 300). 입장의 임대
    /// 재판독은 이 시각보다 엄격히 먼저 쓰인 `grant` 만 견딘다. 1단과 공유를 허용하지 않은 수동 경로는 `nil`
    /// 이고 그러면 살아 있는 임대 하나로 거부한다.
    ///
    /// **메모리에만 산다.** 이 형은 직렬화되지 않고 기록의 기증자는 입장이 따로 만들므로, 재시작이 경계를
    /// 되살려 다른 결정에 적용할 길이 없다.
    package let toleratedGrantsWrittenBy: Int64?
    /// 틱의 센서스가 idle 로 확인한 `grant` 보유 구성원(계정 id 와 인벤토리 디렉터리). 입장은 이 집합 밖의
    /// 구성원이 쥔 `grant` 를 견디지 않는다.
    package let toleratedGrantHolders: [BorrowGroupMember]
    /// 공유 차용 — 기증자 디렉터리에서 단계 세션이 도는 계정을 고른 3단 기증자이거나, 공유를 허용한 수동
    /// 경로가 묵은 `grant` 만 쥔 그룹에 낸 기증자다. 메커니즘은 기증자 슬롯을 비우지 않고 cc 에 사본만 넣는다.
    /// 1단·2단과 공유를 허용하지 않은 수동 경로는 거짓이다. **메모리에만 산다.**
    package let share: Bool
    /// 차용을 시작하는 판독에서 cc 행(홈)이 5시간 한도 없음이었는가. 입장이 기록으로 옮긴다.
    package let homeFiveHourUnlimited: Bool

    package init(id: String, configDir: String, triggerWindow: BorrowTriggerWindow,
                 homeWindows: BorrowHomeWindows, toleratedGrantsWrittenBy: Int64? = nil,
                 toleratedGrantHolders: [BorrowGroupMember] = [], share: Bool = false,
                 homeFiveHourUnlimited: Bool = false) {
        self.id = id
        self.configDir = configDir
        self.triggerWindow = triggerWindow
        self.homeWindows = homeWindows
        self.toleratedGrantsWrittenBy = toleratedGrantsWrittenBy
        self.toleratedGrantHolders = toleratedGrantHolders
        self.share = share
        self.homeFiveHourUnlimited = homeFiveHourUnlimited
    }
}

/// 차용 기록의 단계. 닫힌 열거다.
///
/// 디스크에는 `state`(앞 마디)와 `stage`(전체 이름) 두 키로 나뉘어 실린다. `state` 는 라우터와
/// 상태 줄이 읽는 공개 값이고, `stage` 는 cc-lane 만 읽는 진행 값이다. 둘이 어긋난 기록은 손상이다.
package enum BorrowPhase: Sendable, Hashable {
    case none
    case intent(Intent)
    case borrowed(Borrowed)
    case returning(Returning)

    package enum Intent: String, CaseIterable, Sendable {
        case admit, park, inject, empty
    }

    /// `shared` 는 기증자 슬롯을 비우지 않은 공유 차용의 정상 상태, `convert` 는 공유를 옮김으로 바꾸는
    /// 진행 단계다. 둘 다 `state` 가 `borrowed` 라 라우터가 읽는 값은 바뀌지 않는다.
    package enum Borrowed: String, CaseIterable, Sendable {
        case settle, steady, shared, convert
    }

    package enum Returning: String, CaseIterable, Sendable {
        case writeback, reinject, settle, publish
    }

    /// 모든 단계. 왕복 시험과 판독의 역참조가 이 목록 하나에 기댄다.
    package static var allPhases: [BorrowPhase] {
        [.none]
            + Intent.allCases.map(BorrowPhase.intent)
            + Borrowed.allCases.map(BorrowPhase.borrowed)
            + Returning.allCases.map(BorrowPhase.returning)
    }

    /// 기록의 `state` 값.
    package var stateName: String {
        switch self {
        case .none: return "none"
        case .intent: return "intent"
        case .borrowed: return "borrowed"
        case .returning: return "returning"
        }
    }

    /// 기록의 `stage` 값. `none` 은 앞 마디만 갖는다.
    package var stageName: String {
        switch self {
        case .none: return "none"
        case .intent(let stage): return "intent/\(stage.rawValue)"
        case .borrowed(let stage): return "borrowed/\(stage.rawValue)"
        case .returning(let stage): return "returning/\(stage.rawValue)"
        }
    }

    /// 두 디스크 값에서 단계를 되찾는다. 어느 하나라도 열거 밖이거나 둘이 어긋나면 `nil` 이다.
    init?(state: String, stage: String) {
        guard let phase = BorrowPhase.allPhases.first(where: { $0.stageName == stage }),
              phase.stateName == state
        else { return nil }
        self = phase
    }
}

/// 기증자 할당량 그룹의 구성원. `intent/admit` 이 만들어 기록의 수명 동안 바꾸지 않는다.
///
/// 조직 해시나 uuid 는 싣지 않는다 — 라우터와 주고받는 기록에 조직 데이터가 건너가지 않는다.
package struct BorrowGroupMember: Sendable, Hashable {
    package let id: String
    package let configDir: String

    package init(id: String, configDir: String) {
        self.id = id
        self.configDir = configDir
    }
}

/// 기록이 담는 기증자. 차용 없음(`none`)에서는 기록에 기증자가 없다.
package struct BorrowRecordDonor: Sendable, Equatable {
    package let id: String
    package let configDir: String
    package let group: [BorrowGroupMember]

    package init(id: String, configDir: String, group: [BorrowGroupMember]) {
        self.id = id
        self.configDir = configDir
        self.group = group
    }
}

/// `cc-lane-borrow v1` 기록 한 벌.
///
/// 토큰 값과 그 요약값은 담지 않는다. 쓰는 쪽은 레인 잠금 아래의 조정자 경로뿐이다.
package struct BorrowRecord: Sendable, Equatable {
    package static let schema = "cc-lane-borrow v1"

    package var phase: BorrowPhase
    package var laneConfigDir: String
    package var donor: BorrowRecordDonor?
    package var triggerWindow: BorrowTriggerWindow?
    package var homeWindows: BorrowHomeWindows
    /// 홈 슬러그.
    package var home: String?
    package var sinceEpoch: Int64
    package var nonce: String
    package var writtenAtEpoch: Int64
    /// 정착 기한. 정착 단계에서만 의미가 있다.
    package var notBeforeEpoch: Int64?
    /// 반환 되돌이 횟수.
    package var attempt: Int64
    /// 공유 차용. 입장에서 반환 끝까지 실려 반환의 되쓰기가 공유였음을 안다. 옮김으로 전환하면 지워진다.
    package var share: Bool
    /// 차용을 시작할 때 홈이 5시간 한도 없음이었는가. 반환 하한과 재개 시각이 이 값이 참이면 주간 창만 본다.
    /// 차용 동안 홈 판정이 바뀌어도 시작 때 값을 유지한다.
    package var homeFiveHourUnlimited: Bool

    package init(phase: BorrowPhase, laneConfigDir: String, donor: BorrowRecordDonor?,
                 triggerWindow: BorrowTriggerWindow?, homeWindows: BorrowHomeWindows, home: String?,
                 sinceEpoch: Int64, nonce: String, writtenAtEpoch: Int64, notBeforeEpoch: Int64?,
                 attempt: Int64, share: Bool = false, homeFiveHourUnlimited: Bool = false) {
        self.phase = phase
        self.laneConfigDir = laneConfigDir
        self.donor = donor
        self.triggerWindow = triggerWindow
        self.homeWindows = homeWindows
        self.home = home
        self.sinceEpoch = sinceEpoch
        self.nonce = nonce
        self.writtenAtEpoch = writtenAtEpoch
        self.notBeforeEpoch = notBeforeEpoch
        self.attempt = attempt
        self.share = share
        self.homeFiveHourUnlimited = homeFiveHourUnlimited
    }

    /// 차용 없음으로 되돌린 기록. 레인 디렉터리와 nonce 만 남기고 차용 값을 모두 지운다.
    ///
    /// 키체인 쓰기 전의 철회가 이것을 쓴다. 기증자와 그룹을 남기면 `none` 인데도 그룹이 보이는
    /// 기록이 되고, 그 값을 믿는 판독기가 생길 자리를 만든다.
    package func revertedToNone(at epoch: Int64) -> BorrowRecord {
        BorrowRecord(phase: .none, laneConfigDir: laneConfigDir, donor: nil, triggerWindow: nil,
                     homeWindows: .unknown, home: nil, sinceEpoch: 0, nonce: nonce,
                     writtenAtEpoch: epoch, notBeforeEpoch: nil, attempt: 0)
    }
}

/// 기록 판독의 결과. 셋이며 둘로 접지 않는다.
package enum BorrowRecordRead: Sendable, Equatable {
    /// 파일이 없다.
    case absent
    case valid(BorrowRecord)
    /// 있으나 읽을 수 없거나 계약에 맞지 않는다. **절대 `none` 으로 읽지 않는다** — 손상을
    /// 차용 없음으로 읽으면 차용 중인 기증자 그룹의 배제가 조용히 풀린다.
    case corrupt
}

/// 기록 저장소 이음매. 시험은 메모리 구현으로 쓰기 실패를 몬다.
package protocol BorrowRecordStoring: Sendable {
    func read() -> BorrowRecordRead
    func write(_ record: BorrowRecord) throws
}

/// 파일 기록 저장소. 경로는 주입만 받고 스스로 계산하지 않는다.
package struct BorrowRecordFile: BorrowRecordStoring {
    /// 판독 상한. 기록은 그룹 목록을 담아도 수 KiB 를 넘지 않으므로, 이보다 크면 손상이다.
    static let readLimit = 64 * 1024

    package let url: URL

    package init(url: URL) {
        self.url = url
    }

    package func read() -> BorrowRecordRead {
        switch BoundedFileRead.read(url, limit: Self.readLimit) {
        case .contents(let data):
            return BorrowRecordCodec.decode(data)
        case .oversize:
            return .corrupt
        case .unavailable:
            // 열지 못한 것과 없는 것을 가른다. 있는데 못 연 파일을 부재로 읽으면 손상이 `none` 이 된다.
            return FileManager.default.fileExists(atPath: url.path) ? .corrupt : .absent
        }
    }

    /// 같은 디렉터리 임시 파일 → fsync → 권한 600 → rename → 디렉터리 fsync.
    package func write(_ record: BorrowRecord) throws {
        try StoreIO.writeAtomic(BorrowRecordCodec.encode(record), to: url,
                                permissions: .ownerReadWrite, durability: .standard)
    }
}

/// 기록의 CanonJSON 인코드·디코드. 키 철자는 이 형 하나가 안다.
enum BorrowRecordCodec {
    enum Key {
        static let schema = "schema"
        static let state = "state"
        static let laneConfigDir = "lane_config_dir"
        static let donor = "donor"
        static let triggerWindow = "trigger_window"
        static let homeWindows = "home_windows"
        static let sinceEpoch = "since_epoch"
        static let nonce = "nonce"
        static let writtenAtEpoch = "written_at_epoch"
        static let home = "home"
        static let stage = "stage"
        static let notBeforeEpoch = "not_before_epoch"
        static let attempt = "attempt"
        static let share = "share"
        static let homeFiveHourUnlimited = "home_five_hour_unlimited"
        static let id = "id"
        static let configDir = "config_dir"
        static let group = "group"
        static let fiveHour = "five_hour"
        static let sevenDay = "seven_day"
        static let utilizationBP = "utilization_bp"
        static let resetsAtEpoch = "resets_at_epoch"
    }

    static func encode(_ record: BorrowRecord) -> Data {
        var object = JSONObject()
        object.set(Key.schema, .mint(BorrowRecord.schema))
        object.set(Key.state, .mint(record.phase.stateName))
        object.set(Key.laneConfigDir, .mint(record.laneConfigDir))
        object.set(Key.donor, record.donor.map(encodeDonor) ?? .null)
        object.set(Key.triggerWindow, record.triggerWindow.map { .mint($0.rawValue) } ?? .null)
        object.set(Key.homeWindows, encodeWindows(record.homeWindows))
        object.set(Key.sinceEpoch, .mint(record.sinceEpoch))
        object.set(Key.nonce, .mint(record.nonce))
        object.set(Key.writtenAtEpoch, .mint(record.writtenAtEpoch))
        object.set(Key.home, record.home.map { .mint($0) } ?? .null)
        object.set(Key.stage, .mint(record.phase.stageName))
        object.set(Key.notBeforeEpoch, record.notBeforeEpoch.map { .mint($0) } ?? .null)
        object.set(Key.attempt, .mint(record.attempt))
        // 선택 키라 참일 때만 싣는다 — 공유가 아닌 기록의 바이트는 이 키 전과 같다.
        if record.share { object.set(Key.share, .bool(true)) }
        // 같은 이유로 참일 때만 싣는다 — 홈이 한도 없음이 아니었던 기록의 바이트는 이 키 전과 같다.
        if record.homeFiveHourUnlimited { object.set(Key.homeFiveHourUnlimited, .bool(true)) }
        return CanonJSON.encodeToData(.object(object), .pretty)
    }

    /// 모르는 키는 무시한다. 아는 키가 빠졌거나 형이 틀리면 손상이다. 선택 키 `share`·`home_five_hour_unlimited`
    /// 는 없으면 거짓이고, 있는데 불리언이 아니면 손상이다.
    static func decode(_ data: Data) -> BorrowRecordRead {
        guard let parsed = try? CanonJSON.parse(data), case .object(let object) = parsed,
              string(object, Key.schema) == BorrowRecord.schema,
              let state = string(object, Key.state),
              let stage = string(object, Key.stage),
              let phase = BorrowPhase(state: state, stage: stage),
              let laneConfigDir = string(object, Key.laneConfigDir),
              let donor = nullable(object, Key.donor, decodeDonor),
              let trigger = nullable(object, Key.triggerWindow, { value in
                  stringValue(value).flatMap(BorrowTriggerWindow.init(rawValue:))
              }),
              case .present(let windowsValue) = object.get(Key.homeWindows),
              let windows = decodeWindows(windowsValue),
              let home = nullable(object, Key.home, stringValue),
              let since = int(object, Key.sinceEpoch),
              let nonce = string(object, Key.nonce),
              let writtenAt = int(object, Key.writtenAtEpoch),
              let notBefore = nullable(object, Key.notBeforeEpoch, int64Value),
              let attempt = int(object, Key.attempt),
              let share = optionalBool(object, Key.share),
              let homeUnlimited = optionalBool(object, Key.homeFiveHourUnlimited)
        else { return .corrupt }
        return .valid(BorrowRecord(phase: phase, laneConfigDir: laneConfigDir, donor: donor,
                                   triggerWindow: trigger, homeWindows: windows, home: home,
                                   sinceEpoch: since, nonce: nonce, writtenAtEpoch: writtenAt,
                                   notBeforeEpoch: notBefore, attempt: attempt, share: share,
                                   homeFiveHourUnlimited: homeUnlimited))
    }

    /// 없어도 되는 불리언 키. 없으면 거짓, 불리언이 아니면 `nil`(손상)이다.
    private static func optionalBool(_ object: JSONObject, _ key: String) -> Bool? {
        switch object.get(key) {
        case .absent: return false
        case .present(.bool(let value)): return value
        case .present: return nil
        }
    }

    // MARK: 인코드 조각

    private static func encodeDonor(_ donor: BorrowRecordDonor) -> JSONValue {
        var object = JSONObject()
        object.set(Key.id, .mint(donor.id))
        object.set(Key.configDir, .mint(donor.configDir))
        object.set(Key.group, .array(donor.group.map { member in
            var entry = JSONObject()
            entry.set(Key.id, .mint(member.id))
            entry.set(Key.configDir, .mint(member.configDir))
            return .object(entry)
        }))
        return .object(object)
    }

    private static func encodeWindows(_ windows: BorrowHomeWindows) -> JSONValue {
        func reading(_ value: BorrowWindowReading) -> JSONValue {
            var object = JSONObject()
            object.set(Key.utilizationBP, value.utilizationBP.map { .mint($0) } ?? .null)
            object.set(Key.resetsAtEpoch, value.resetsAtEpoch.map { .mint($0) } ?? .null)
            return .object(object)
        }
        var object = JSONObject()
        object.set(Key.fiveHour, reading(windows.fiveHour))
        object.set(Key.sevenDay, reading(windows.sevenDay))
        return .object(object)
    }

    // MARK: 디코드 조각

    private static func decodeDonor(_ value: JSONValue) -> BorrowRecordDonor? {
        guard case .object(let object) = value,
              let id = string(object, Key.id),
              let configDir = string(object, Key.configDir),
              case .present(.array(let entries)) = object.get(Key.group)
        else { return nil }
        var group: [BorrowGroupMember] = []
        for entry in entries {
            guard case .object(let member) = entry,
                  let memberID = string(member, Key.id),
                  let memberDir = string(member, Key.configDir)
            else { return nil }
            group.append(BorrowGroupMember(id: memberID, configDir: memberDir))
        }
        return BorrowRecordDonor(id: id, configDir: configDir, group: group)
    }

    private static func decodeWindows(_ value: JSONValue) -> BorrowHomeWindows? {
        func reading(_ object: JSONObject, _ key: String) -> BorrowWindowReading? {
            guard case .present(.object(let window)) = object.get(key),
                  let utilization = nullable(window, Key.utilizationBP, int64Value),
                  let resets = nullable(window, Key.resetsAtEpoch, int64Value)
            else { return nil }
            return BorrowWindowReading(utilizationBP: utilization, resetsAtEpoch: resets)
        }
        guard case .object(let object) = value,
              let fiveHour = reading(object, Key.fiveHour),
              let sevenDay = reading(object, Key.sevenDay)
        else { return nil }
        return BorrowHomeWindows(fiveHour: fiveHour, sevenDay: sevenDay)
    }

    private static func stringValue(_ value: JSONValue) -> String? {
        guard case .string(let text) = value else { return nil }
        return text.value
    }

    private static func int64Value(_ value: JSONValue) -> Int64? {
        guard case .number(let number) = value else { return nil }
        return number.int64Value
    }

    private static func string(_ object: JSONObject, _ key: String) -> String? {
        guard case .present(let value) = object.get(key) else { return nil }
        return stringValue(value)
    }

    private static func int(_ object: JSONObject, _ key: String) -> Int64? {
        guard case .present(let value) = object.get(key) else { return nil }
        return int64Value(value)
    }

    /// 있어야 하고 `null` 이 허용되는 키. 바깥 `nil` 은 결손이나 형 불일치(손상), 안쪽 `nil` 은 `null` 이다.
    private static func nullable<T>(_ object: JSONObject, _ key: String,
                                    _ decode: (JSONValue) -> T?) -> T?? {
        guard case .present(let value) = object.get(key) else { return nil }
        if case .null = value { return .some(nil) }
        guard let decoded = decode(value) else { return nil }
        return .some(decoded)
    }
}

/// 조정자에 넣는 차용 배선. 없으면 차용 의도는 적용 전에 `wiringAbsent` 로 거부된다.
///
/// 경로는 모두 주입만 받는다 — 기록 경로를 여기서 계산하면 시험이 사용자의 실제 상태 디렉터리에
/// 닿을 자리가 생긴다.
package struct BorrowWiring: Sendable {
    /// 차용 의도 셋의 적용·검증·자동 롤백을 맡는다.
    package let mechanism: any MutationMechanism
    package let recordStore: any BorrowRecordStoring
    /// 잠금 아래 배제 검사.
    package let exclusion: BorrowExclusion
    package let recordFile: URL
    /// 그룹 구성이 읽는 `usage.json`.
    package let usageFile: URL
    /// 라우터 임대 디렉터리.
    package let leasesDirectory: URL
    /// 반환 마지막 단계의 발행.
    package let publisher: any BorrowPublishing

    package init(mechanism: any MutationMechanism, recordStore: any BorrowRecordStoring,
                 exclusion: BorrowExclusion, recordFile: URL, usageFile: URL, leasesDirectory: URL,
                 publisher: any BorrowPublishing) {
        self.mechanism = mechanism
        self.recordStore = recordStore
        self.exclusion = exclusion
        self.recordFile = recordFile
        self.usageFile = usageFile
        self.leasesDirectory = leasesDirectory
        self.publisher = publisher
    }
}

/// 차용 결과. 할 일이 없었으면 `before == after` 다.
///
/// 토큰 값·요약값·토큰에서 유도한 필드를 넣지 않는다.
package struct BorrowTransition: Sendable, Equatable {
    package let lane: LaneID
    package let before: BorrowPhase
    package let after: BorrowPhase
    package let donorID: String?
    package let notBeforeEpoch: Int64?
    /// 이 변형의 공유 점검이 두 사본을 맞추며 쓴 방향. 쓰지 않았으면 `nil` 이다.
    package let shareSync: BorrowShareSync?

    package init(lane: LaneID, before: BorrowPhase, after: BorrowPhase, donorID: String?,
                 notBeforeEpoch: Int64?, shareSync: BorrowShareSync? = nil) {
        self.lane = lane
        self.before = before
        self.after = after
        self.donorID = donorID
        self.notBeforeEpoch = notBeforeEpoch
        self.shareSync = shareSync
    }
}

/// 공유 차용 동안 두 사본을 "더 새것이 이긴다" 로 맞춘 쓰기의 방향. 원시값이 감사 행에 실린다.
package enum BorrowShareSync: String, Sendable, Equatable {
    /// cc 사본을 기증자 슬롯에 썼다.
    case laneToDonor = "lane_to_donor"
    /// 기증자 사본을 cc 슬롯에 썼다.
    case donorToLane = "donor_to_lane"
}

/// 키체인 쓰기 전의 차용 거부. 닫힌 열거다. 그룹 구성·admit 판정이 `Result` 의 실패로 나르고, 공유를 허용한
/// 수동 시작의 제출 전 거부 넷(`leaseGrantYoung`·`leaseWait`·`leaseRunner`·`controllerUnavailable`)과 수동 시작의 시각 고정
/// 거부(`visualPin`)는 CLI 명령 코어가 직접 만든다.
package enum BorrowRefusal: Error, Sendable, Equatable {
    /// 조정자에 차용 배선이 없다.
    case wiringAbsent
    /// 기록이 `none` 이 아니다.
    case recordBusy
    /// 기록이 손상이다.
    case recordCorrupt
    /// 첫 키체인 쓰기 전의 기록 rename 이나 철회 쓰기가 실패했다.
    case recordWriteFailed
    /// `usage.json` 을 쓸 수 없다.
    case usageUnusable
    /// 기증자 조직을 두 출처 모두에서 모른다.
    case donorGroupUnknown
    /// 기증자 그룹에 살아 있는 임대가 있어 기록을 `none` 으로 철회했다.
    case admitRefused
    /// 임대 표를 판정할 수 없어 기록을 `none` 으로 철회했다.
    case leaseTableUndecidable
    // 아래는 차용 절차의 사전 조건마다 하나다.
    /// 차용 기능이 꺼져 있다.
    case borrowDisabled
    /// 인벤토리에 대화형 예약 cc 행이 없다.
    case homeNotReserved
    /// 레인 `cc` 가 볼트에서 바인딩되어 있지 않다.
    case laneUnbound
    /// 기증자가 후보 조건을 만족하지 않는다.
    case donorIneligible
    /// 키체인 항목 하나 이상을 읽을 수 없다.
    case keychainAccessDenied
    /// 나가는(홈) 토큰의 만료까지 남은 시간이 모자란다.
    case outgoingTokenExpiring
    /// 공유 기증자의 grant 가 살아 있지 않거나 만료까지 공유 시작 여유가 남지 않았다.
    case shareGrantExpiring
    // 아래는 홈 결합의 사전 조건이다.
    /// 홈 계정이 로그인돼 있지 않다 — 레인 문서에 계정 uuid 가 없거나 비었거나, 레인의 라이브 슬롯이 없다.
    case homeNotLoggedIn
    /// 레인 `cc` 가 홈 아닌 계정에 묶여 있거나, 풀에 없는 홈 슬러그에 묶여 있다.
    case laneBoundElsewhere
    // 아래는 공유를 허용한 수동 시작의 제출 전 거부다.
    /// 기증자 그룹의 살아 있는 `grant` 가 견딜 만큼 묵지 않았다.
    case leaseGrantYoung
    /// 기증자 그룹을 지명한 살아 있는 대기 예약이 있다.
    case leaseWait
    /// 기증자 그룹을 cc-lane 의 살아 있는 실행 임대가 쥐고 있다.
    case leaseRunner
    /// 공유를 점검하고 끝낼 앱 차용 컨트롤러의 생존 신호가 살아 있지 않다.
    case controllerUnavailable
    // 아래는 공유 허용 여부와 무관한 수동 시작의 제출 전 거부다.
    /// 지정한 계정이 살아 있는 런의 시각 발행 고정 그룹에 든다.
    case visualPin
}

/// 반환·진행의 실패. 단계를 유지하고 다음 진행이 이어 간다.
package enum BorrowStepFailure: Sendable, Equatable {
    case step(StepFailure)
    /// 덮기 전 재판독이 기대한 사본과 어긋났다.
    case recheckMismatch
    /// 발행이 실패했다.
    case publishFailed
}

/// 분쟁이 난 슬롯.
package enum BorrowSlotRole: Sendable, Equatable {
    case lane
    case donor
    case parking
}

/// 아무것도 쓰지 않고 기록을 보존한 분쟁의 보고.
package struct BorrowDisputeReport: Sendable, Equatable {
    package let lane: LaneID
    package let phase: BorrowPhase
    package let slot: BorrowSlotRole

    package init(lane: LaneID, phase: BorrowPhase, slot: BorrowSlotRole) {
        self.lane = lane
        self.phase = phase
        self.slot = slot
    }
}
