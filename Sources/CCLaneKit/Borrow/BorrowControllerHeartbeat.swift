import Foundation

// MARK: - 이음매

/// 앱 컨트롤러 생존 신호의 쓰기 자리. 준비된 컨트롤러가 틱을 마칠 때마다 그 틱의 시각을 쓴다.
///
/// 쓰기 실패는 던지지 않고 버린다 — 신호가 끊기면 읽는 쪽이 낡음으로 보므로 따로 감사하지 않는다.
protocol BorrowControllerHeartbeatWriting: Sendable {
    func beat(at epoch: Int64)
}

/// 생존 신호를 쓰지 않는 자리. 쓰기 자리를 넘기지 않은 배선의 기본값이다.
struct NoBorrowControllerHeartbeat: BorrowControllerHeartbeatWriting {
    func beat(at epoch: Int64) {}
}

/// 생존 신호의 판독 자리. 명령 코어가 공유 차용을 시작하기 전에 앱 컨트롤러가 돌고 있는지 본다.
protocol BorrowControllerSignalSource: Sendable {
    func signal(now: Int64) -> BorrowControllerSignal
}

// MARK: - 판정

/// 생존 신호의 판정. 살아 있음 말고는 모두 사용 불가이며, 그 상태 문자열이 거절 줄과 감사 행에 실린다.
enum BorrowControllerSignal: Equatable, Sendable {
    case live
    /// 신호 파일이 없다.
    case absent
    /// 신호 파일이 손상이거나 스키마·형이 맞지 않는다.
    case corrupt
    /// 마지막 틱 시각이 살아 있음의 창 밖이다. 값은 지금에서 그 시각을 뺀 초이고, 미래 시각이면 음수다.
    case stale(seconds: Int64)

    /// 사용 불가의 상태 문자열. 살아 있으면 `nil` 이다.
    var state: String? {
        switch self {
        case .live: return nil
        case .absent: return "absent"
        case .corrupt: return "corrupt"
        case .stale(let seconds): return "stale:\(seconds)"
        }
    }

    /// 마지막 틱 시각을 지금과 대조한다. 살아 있음은 틱 주기 세 번 안에 쓴 신호이고, 틱 주기 한 번보다 먼
    /// 미래 시각은 시계가 어긋난 신호라 낡음으로 본다.
    static func judge(_ read: BorrowControllerHeartbeatRead, now: Int64) -> BorrowControllerSignal {
        switch read {
        case .absent: return .absent
        case .corrupt: return .corrupt
        case .valid(let tickedAt):
            let period = BorrowPolicyConfig.tickPeriodSeconds
            let age = now - tickedAt
            guard age <= 3 * period, tickedAt <= now + period else { return .stale(seconds: age) }
            return .live
        }
    }
}

/// 생존 신호 파일 판독의 결과. 없음과 손상을 접지 않는다 — 거절 줄이 둘을 다르게 알린다.
enum BorrowControllerHeartbeatRead: Equatable, Sendable {
    case absent
    case valid(tickedAt: Int64)
    case corrupt
}

// MARK: - 파일

/// 사용량 디렉터리의 `borrow-controller.json`. 앱 컨트롤러가 쓰고 CLI 가 읽는다.
struct BorrowControllerHeartbeatFile: BorrowControllerHeartbeatWriting, BorrowControllerSignalSource {
    static let fileName = "borrow-controller.json"
    static let schema = "cc-lane-borrow-controller v1"
    /// 판독 상한. 키 두 개라 이보다 크면 손상이다.
    static let readLimit = 64 * 1024

    private enum Key {
        static let schema = "schema"
        static let tickedAtEpoch = "ticked_at_epoch"
    }

    let url: URL

    /// 사용량 디렉터리 아래의 신호 파일.
    static func file(usageDirectory: URL) -> URL {
        usageDirectory.appendingPathComponent(fileName)
    }

    /// 같은 디렉터리 임시 파일 → fsync → 권한 600 → rename. 실패는 버린다.
    func beat(at epoch: Int64) {
        try? StoreIO.writeAtomic(Self.encode(tickedAt: epoch), to: url, permissions: .ownerReadWrite,
                                 durability: .standard)
    }

    func signal(now: Int64) -> BorrowControllerSignal {
        BorrowControllerSignal.judge(read(), now: now)
    }

    /// 없음·유효·손상의 셋으로 읽는다. 있는데 열지 못한 파일은 손상이다.
    func read() -> BorrowControllerHeartbeatRead {
        switch BoundedFileRead.read(url, limit: Self.readLimit) {
        case .contents(let data):
            return Self.decode(data)
        case .oversize:
            return .corrupt
        case .unavailable:
            return FileManager.default.fileExists(atPath: url.path) ? .corrupt : .absent
        }
    }

    static func encode(tickedAt epoch: Int64) -> Data {
        var object = JSONObject()
        object.set(Key.schema, .mint(schema))
        object.set(Key.tickedAtEpoch, .mint(epoch))
        return CanonJSON.encodeToData(.object(object), .pretty)
    }

    /// 모르는 키는 무시한다. 스키마가 다르거나 시각이 정수가 아니면 손상이다.
    static func decode(_ data: Data) -> BorrowControllerHeartbeatRead {
        guard let parsed = try? CanonJSON.parse(data), case .object(let object) = parsed,
              case .present(.string(let schemaText)) = object.get(Key.schema), schemaText.value == schema,
              case .present(.number(let number)) = object.get(Key.tickedAtEpoch),
              let tickedAt = number.int64Value
        else { return .corrupt }
        return .valid(tickedAt: tickedAt)
    }
}
