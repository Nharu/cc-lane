import Foundation

// 수집 상태 파일 `usage-collection.json`. 수집기가 계정 id 별 결과를 원자 교체로 쓰고, 발행기는 읽기만 한다.
// 계정마다 축자 `config_dir`, 마지막 성공 관측(두 창 원값과 관측 시각), 마지막 시도 시각과 사유, 다음 시도
// 시각, 연속 실패 수, 자격 거부 수와 거부로 멈춘 시각·자격 지문을 싣는다. 토큰과 응답 본문은 싣지 않는다. 시각은
// 모두 epoch 초다.

/// 수집 실패 사유의 닫힌 목록. 원시값이 파일·로그에 실리는 철자다.
enum UsageCollectionReason: String, Sendable, Equatable, CaseIterable, Codable {
    /// 키체인 항목이 없다.
    case credentialMissing = "credential-missing"
    /// 허용 창이 뜰 판독이거나 판독 실패·유예 중이거나, 자격의 모양을 알아보지 못했다.
    case credentialUnreadable = "credential-unreadable"
    /// 리프레시 토큰이 없거나 만료됐거나, 갱신하지 않기로 한 만료 토큰이다.
    case tokenExpired = "token-expired"
    case refreshFailed = "refresh-failed"
    case refreshWriteFailed = "refresh-write-failed"
    /// 401·403.
    case unauthorized
    /// 429.
    case rateLimited = "rate-limited"
    /// 그 밖의 상태 코드.
    case httpError = "http-error"
    case networkError = "network-error"
    case parseError = "parse-error"
}

/// 저장하는 창 하나. `utilization` 은 분율이다.
struct UsageCollectionWindow: Sendable, Equatable, Codable {
    let utilization: Double
    let resetsAtEpoch: Int64?

    init(utilization: Double, resetsAtEpoch: Int64?) {
        self.utilization = utilization
        self.resetsAtEpoch = resetsAtEpoch
    }

    init(_ window: OAuthUsageWindow) {
        self.init(utilization: window.utilization, resetsAtEpoch: window.resetsAtEpoch)
    }

    enum CodingKeys: String, CodingKey {
        case utilization
        case resetsAtEpoch = "resets_at_epoch"
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(utilization, forKey: .utilization)
        try container.encode(resetsAtEpoch, forKey: .resetsAtEpoch)
    }
}

/// 마지막 성공 관측.
struct UsageCollectionSuccess: Sendable, Equatable, Codable {
    let fiveHour: UsageCollectionWindow?
    let sevenDay: UsageCollectionWindow?
    let observedAtEpoch: Int64

    init(fiveHour: UsageCollectionWindow?, sevenDay: UsageCollectionWindow?, observedAtEpoch: Int64) {
        self.fiveHour = fiveHour
        self.sevenDay = sevenDay
        self.observedAtEpoch = observedAtEpoch
    }

    init(_ observation: OAuthUsageObservation) {
        self.init(fiveHour: observation.fiveHour.map(UsageCollectionWindow.init),
                  sevenDay: observation.sevenDay.map(UsageCollectionWindow.init),
                  observedAtEpoch: observation.observedAtEpoch)
    }

    enum CodingKeys: String, CodingKey {
        case fiveHour = "five_hour"
        case sevenDay = "seven_day"
        case observedAtEpoch = "observed_at_epoch"
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(fiveHour, forKey: .fiveHour)
        try container.encode(sevenDay, forKey: .sevenDay)
        try container.encode(observedAtEpoch, forKey: .observedAtEpoch)
    }
}

/// 계정 하나의 수집 상태.
struct UsageCollectionEntry: Sendable, Equatable {
    /// 축자 `config_dir`. 인벤토리의 값과 바이트로 견준다.
    let configDir: String
    var lastSuccess: UsageCollectionSuccess?
    var lastAttemptAtEpoch: Int64?
    /// 마지막 시도가 실패했으면 그 사유, 성공했으면 `nil`.
    var lastReason: UsageCollectionReason?
    var nextAttemptAtEpoch: Int64
    var consecutiveFailures: Int
    /// 마지막 시도가 자격 때문에 실패했으면 그 종류. 성공했거나 다른 원인이면 `nil`.
    var lastFailureKind: CredentialReadFailureKind?
    /// 마지막 성공이나 자격 변경 뒤로 서버가 자격을 거부한 횟수. 다른 실패는 올리지도 지우지도 않는다.
    var authRejections: Int
    /// 거부가 한도에 닿아 요청을 멈춘 시각.
    var stoppedAtEpoch: Int64?
    /// 멈출 때 거부된 자격의 지문. 자격이 이것과 달라지면 다시 요청한다.
    var stoppedCredential: String?

    /// 자격이 바뀔 때까지 요청을 멈춘 계정이다.
    var isStopped: Bool { stoppedAtEpoch != nil && stoppedCredential != nil }

    init(configDir: String, lastSuccess: UsageCollectionSuccess? = nil, lastAttemptAtEpoch: Int64? = nil,
         lastReason: UsageCollectionReason? = nil, nextAttemptAtEpoch: Int64 = 0, consecutiveFailures: Int = 0,
         lastFailureKind: CredentialReadFailureKind? = nil, authRejections: Int = 0, stoppedAtEpoch: Int64? = nil,
         stoppedCredential: String? = nil) {
        self.configDir = configDir
        self.lastSuccess = lastSuccess
        self.lastAttemptAtEpoch = lastAttemptAtEpoch
        self.lastReason = lastReason
        self.nextAttemptAtEpoch = nextAttemptAtEpoch
        self.consecutiveFailures = consecutiveFailures
        self.lastFailureKind = lastFailureKind
        self.authRejections = authRejections
        self.stoppedAtEpoch = stoppedAtEpoch
        self.stoppedCredential = stoppedCredential
    }
}

/// 파일 전체. 계정 id → 상태.
struct UsageCollectionState: Sendable, Equatable {
    var accounts: [String: UsageCollectionEntry] = [:]

    /// 인벤토리와 맞춘 상태. 인벤토리에 없는 id 와 `config_dir` 이 어긋난 항목을 버린다 — 어긋난 계정은
    /// 빈 상태로 새로 시작한다.
    func reconciled(with inventory: [InventoryAccount]) -> UsageCollectionState {
        var kept: [String: UsageCollectionEntry] = [:]
        for account in inventory {
            if let entry = accounts[account.id], entry.configDir == account.configDir {
                kept[account.id] = entry
            }
        }
        return UsageCollectionState(accounts: kept)
    }
}

enum UsageCollectionStore {
    static let schema = "cc-lane-usage-collection v1"
    static let fileName = "usage-collection.json"
    /// 판독 상한. 계정 수십 개를 담아도 수십 KiB 다.
    static let readLimit = 1024 * 1024

    /// 파일을 읽는다. 없거나, 읽을 수 없거나, 스키마가 다르거나, 깨졌으면 빈 상태다. 알 수 없는 사유를 든
    /// 항목은 그 항목만 버린다.
    static func load(from url: URL) -> UsageCollectionState {
        guard case .contents(let data) = BoundedFileRead.read(url, limit: readLimit) else {
            return UsageCollectionState()
        }
        return decode(data)
    }

    static func decode(_ data: Data) -> UsageCollectionState {
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: data), envelope.schema == schema else {
            return UsageCollectionState()
        }
        var accounts: [String: UsageCollectionEntry] = [:]
        for (id, stored) in envelope.accounts {
            if let entry = stored.entry { accounts[id] = entry }
        }
        return UsageCollectionState(accounts: accounts)
    }

    static func encode(_ state: UsageCollectionState) -> Data {
        let envelope = Envelope(schema: schema, accounts: state.accounts.mapValues(StoredEntry.init))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        // 저장하는 형은 모두 인코딩할 수 있는 값만 가지므로 실패하지 않는다.
        return (try? encoder.encode(envelope)) ?? Data()
    }

    /// 같은 디렉터리 임시 파일 → fsync → 권한 600 → rename → 디렉터리 fsync.
    static func write(_ state: UsageCollectionState, to url: URL) throws {
        try StoreIO.writeAtomic(encode(state), to: url, permissions: .ownerReadWrite, durability: .full)
    }

    // MARK: - 부호화

    private struct Envelope: Codable {
        let schema: String
        let accounts: [String: StoredEntry]
    }

    private struct StoredEntry: Codable {
        let configDir: String
        let lastSuccess: UsageCollectionSuccess?
        let lastAttemptAtEpoch: Int64?
        let lastReason: String?
        let nextAttemptAtEpoch: Int64
        let consecutiveFailures: Int
        let lastFailureKind: String?
        /// 거부와 멈춤의 세 칸은 값이 있을 때만 싣고, 없으면 0 이나 없음으로 읽는다.
        let authRejections: Int?
        let stoppedAtEpoch: Int64?
        let stoppedCredential: String?

        enum CodingKeys: String, CodingKey {
            case configDir = "config_dir"
            case lastSuccess = "last_success"
            case lastAttemptAtEpoch = "last_attempt_at_epoch"
            case lastReason = "last_reason"
            case nextAttemptAtEpoch = "next_attempt_at_epoch"
            case consecutiveFailures = "consecutive_failures"
            case lastFailureKind = "last_failure_kind"
            case authRejections = "auth_rejections"
            case stoppedAtEpoch = "stopped_at_epoch"
            case stoppedCredential = "stopped_credential"
        }

        init(_ entry: UsageCollectionEntry) {
            configDir = entry.configDir
            lastSuccess = entry.lastSuccess
            lastAttemptAtEpoch = entry.lastAttemptAtEpoch
            lastReason = entry.lastReason?.rawValue
            nextAttemptAtEpoch = entry.nextAttemptAtEpoch
            consecutiveFailures = entry.consecutiveFailures
            lastFailureKind = entry.lastFailureKind?.rawValue
            authRejections = entry.authRejections == 0 ? nil : entry.authRejections
            stoppedAtEpoch = entry.stoppedAtEpoch
            stoppedCredential = entry.stoppedCredential
        }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(configDir, forKey: .configDir)
            try container.encode(lastSuccess, forKey: .lastSuccess)
            try container.encode(lastAttemptAtEpoch, forKey: .lastAttemptAtEpoch)
            try container.encode(lastReason, forKey: .lastReason)
            try container.encode(nextAttemptAtEpoch, forKey: .nextAttemptAtEpoch)
            try container.encode(consecutiveFailures, forKey: .consecutiveFailures)
            try container.encode(lastFailureKind, forKey: .lastFailureKind)
            try container.encodeIfPresent(authRejections, forKey: .authRejections)
            try container.encodeIfPresent(stoppedAtEpoch, forKey: .stoppedAtEpoch)
            try container.encodeIfPresent(stoppedCredential, forKey: .stoppedCredential)
        }

        /// 사유 철자가 닫힌 목록 밖이거나 연속 실패 수나 거부 수가 음수면 `nil`. 모르는 실패 종류는 종류만 버린다. 멈춘
        /// 시각과 지문 가운데 하나만 있으면 언제 다시 요청할지 정할 수 없으므로 멈추지 않은 것으로 읽는다.
        var entry: UsageCollectionEntry? {
            var reason: UsageCollectionReason?
            if let lastReason {
                guard let known = UsageCollectionReason(rawValue: lastReason) else { return nil }
                reason = known
            }
            guard consecutiveFailures >= 0, authRejections ?? 0 >= 0 else { return nil }
            let kind = lastFailureKind.flatMap(CredentialReadFailureKind.init(rawValue:))
            // 종류 없이 읽지 못했다고만 적힌 항목은 무엇이 실패했는지 모르므로, 적힌 긴 간격을 따르지 않고 곧 다시
            // 시도한다.
            var next = nextAttemptAtEpoch
            if reason == .credentialUnreadable, kind == nil, let lastAttemptAtEpoch {
                let soon = lastAttemptAtEpoch.addingReportingOverflow(UsageCollectionSchedule.credentialTransientSeconds)
                if !soon.overflow { next = min(next, soon.partialValue) }
            }
            let stopped = stoppedAtEpoch != nil && stoppedCredential != nil
            return UsageCollectionEntry(configDir: configDir, lastSuccess: lastSuccess,
                                        lastAttemptAtEpoch: lastAttemptAtEpoch, lastReason: reason,
                                        nextAttemptAtEpoch: next,
                                        consecutiveFailures: consecutiveFailures, lastFailureKind: kind,
                                        authRejections: authRejections ?? 0,
                                        stoppedAtEpoch: stopped ? stoppedAtEpoch : nil,
                                        stoppedCredential: stopped ? stoppedCredential : nil)
        }
    }
}
