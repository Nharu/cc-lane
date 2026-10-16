import Foundation

/// 기기 전체의 운용 단계. 기본은 쉼이다 — 몰아 쓰기는 마감을 붙여 켜고, 마감이 지나면 쉼으로 돌아온다.
///
/// 최상위에 그냥 `Phase` 라는 타입을 두지 않는다. `LoginKeychainRelay`·`NotificationGate` 안의 중첩
/// `Phase` 가 그 범위에서 최상위 이름을 가린다.
package enum OperatingPhase: String, Sendable, Equatable {
    case rest
    case burst
}

/// 판정한 단계가 어디서 왔는가. 라우터의 `phase_source` 와 같은 네 값이다.
package enum OperatingPhaseSource: String, Sendable, Equatable {
    /// 운영자가 선언한 단계가 지금도 유효하다.
    case declared
    /// 기록 파일이 없다.
    case absent
    /// 마감이 지난 몰아 쓰기.
    case expired
    /// 기록을 읽을 수 없거나 계약에 맞지 않는다.
    case corrupt
}

/// 몰아 쓰기 시간이 어디서 왔는가.
package enum BurstLengthSource: String, Sendable, Equatable {
    case declared
    case `default`
}

/// `cc-lane-phase v1` 기록 한 벌. 다섯 키의 원시값 그대로다.
///
/// `phase` 는 문자열 원시값이다 — `rest`·`burst` 밖의 값도 유효한 기록이고, 그 기록을 쉼/`corrupt` 로 읽는 것은
/// 판정(``OperatingPhaseVerdict/judge(_:now:)``)의 몫이다. 같은 이유로 burst 와 마감의 짝, 마감 상한, 몰아 쓰기
/// 시간의 범위도 여기서 막지 않는다.
package struct OperatingPhaseRecord: Sendable, Equatable {
    package static let schema = "cc-lane-phase v1"
    package static let fileName = "phase.json"
    /// 몰아 쓰기 시간의 기본값(8시간).
    package static let defaultBurstLength: Int64 = 28_800
    /// 몰아 쓰기 시간으로 받는 범위(초).
    package static let burstLengthRange: ClosedRange<Int64> = 60...86_400
    /// 쓰는 쪽이 받는 마감의 상한 — 지금부터 이 초 안이다.
    package static let maxDeadlineSeconds: Int64 = 86_400
    /// 읽는 쪽이 쓰는 쪽 상한 위에 더 봐주는 초. 이보다 먼 마감은 상한을 우회한 기록이라 손상으로 읽는다.
    package static let readerSlackSeconds: Int64 = 300

    package var phase: String
    /// 사람이 읽는 정보다. 어떤 판정 규칙도 읽지 않는다.
    package var setAtEpoch: Int64
    package var untilEpoch: Int64?
    package var burstLengthSeconds: Int64

    package init(phase: String, setAtEpoch: Int64, untilEpoch: Int64?, burstLengthSeconds: Int64) {
        self.phase = phase
        self.setAtEpoch = setAtEpoch
        self.untilEpoch = untilEpoch
        self.burstLengthSeconds = burstLengthSeconds
    }
}

/// 기록 파일 판독의 결과. 넷이며 접지 않는다 — `status` 가 읽기 실패와 손상을 다른 종료 코드로 낸다.
package enum OperatingPhaseRead: Sendable, Equatable {
    /// 파일이 없다.
    case absent
    /// 일반 파일인데 바이트를 읽지 못했다(권한, 입출력 오류).
    case unreadable
    /// 심링크이거나 일반 파일이 아니거나, 바이트가 유효 조건을 어긴다.
    case corrupt
    case valid(OperatingPhaseRecord)
}

/// 판독 하나를 지금 시각으로 판정한 결과.
package struct OperatingPhaseVerdict: Sendable, Equatable {
    package let phase: OperatingPhase
    package let source: OperatingPhaseSource
    /// 몰아 쓰기가 지금 유효할 때(burst/`declared`)만 그 마감이다.
    package let untilEpoch: Int64?
    package let burstLengthSeconds: Int64
    package let burstLengthSource: BurstLengthSource

    package init(phase: OperatingPhase, source: OperatingPhaseSource, untilEpoch: Int64?,
                 burstLengthSeconds: Int64, burstLengthSource: BurstLengthSource) {
        self.phase = phase
        self.source = source
        self.untilEpoch = untilEpoch
        self.burstLengthSeconds = burstLengthSeconds
        self.burstLengthSource = burstLengthSource
    }

    /// 라우터의 `rt_phase` 와 같은 일곱 단계를 이 순서대로 적용한다. 읽기 실패는 손상과 같은 쉼/`corrupt` 다.
    ///
    /// 몰아 쓰기 시간은 따로 본다 — 유효한 기록의 값이 범위 안이면 그 값이고, 그 밖은 기본값이다. 단계는 그와
    /// 무관하게 나머지 필드로 판정한다.
    package static func judge(_ read: OperatingPhaseRead, now: Int64) -> OperatingPhaseVerdict {
        let length: (Int64, BurstLengthSource)
        if case .valid(let record) = read,
           OperatingPhaseRecord.burstLengthRange.contains(record.burstLengthSeconds) {
            length = (record.burstLengthSeconds, .declared)
        } else {
            length = (OperatingPhaseRecord.defaultBurstLength, .default)
        }
        func verdict(_ phase: OperatingPhase, _ source: OperatingPhaseSource,
                     until: Int64? = nil) -> OperatingPhaseVerdict {
            OperatingPhaseVerdict(phase: phase, source: source, untilEpoch: until,
                                  burstLengthSeconds: length.0, burstLengthSource: length.1)
        }
        let record: OperatingPhaseRecord
        switch read {
        case .absent:
            return verdict(.rest, .absent)
        case .unreadable, .corrupt:
            return verdict(.rest, .corrupt)
        case .valid(let valid):
            record = valid
        }
        if record.phase == OperatingPhase.burst.rawValue {
            let ceiling = now + OperatingPhaseRecord.maxDeadlineSeconds + OperatingPhaseRecord.readerSlackSeconds
            guard let until = record.untilEpoch, until <= ceiling else { return verdict(.rest, .corrupt) }
            return now < until ? verdict(.burst, .declared, until: until) : verdict(.rest, .expired)
        }
        if record.phase == OperatingPhase.rest.rawValue { return verdict(.rest, .declared) }
        return verdict(.rest, .corrupt)
    }
}

/// 기록의 인코드·디코드. 키 철자는 이 형 하나가 안다.
enum OperatingPhaseCodec {
    enum Key {
        static let schema = "schema"
        static let phase = "phase"
        static let setAtEpoch = "set_at_epoch"
        static let untilEpoch = "until_epoch"
        static let burstLength = "burst_length_s"
    }

    /// 다섯 키만, 이 순서로 한 줄에 싣고 줄바꿈 하나로 끝낸다. 두 레포의 계약 픽스처가 이 바이트다.
    static func encode(_ record: OperatingPhaseRecord) -> Data {
        var object = JSONObject()
        object.set(Key.schema, .mint(OperatingPhaseRecord.schema))
        object.set(Key.phase, .mint(record.phase))
        object.set(Key.setAtEpoch, .mint(record.setAtEpoch))
        object.set(Key.untilEpoch, record.untilEpoch.map { .mint($0) } ?? .null)
        object.set(Key.burstLength, .mint(record.burstLengthSeconds))
        var bytes = CanonJSON.encode(.object(object), .compact)
        bytes.append(0x0A)
        return Data(bytes)
    }

    /// 유효 조건: JSON 객체이고, 스키마가 맞고, 다섯 키가 모두 있으며 `phase` 는 문자열, `set_at_epoch` 는 정수,
    /// `until_epoch` 는 정수나 null, `burst_length_s` 는 정수다. 모르는 추가 키는 손상이 아니다.
    static func decode(_ data: Data) -> OperatingPhaseRead {
        guard let parsed = try? CanonJSON.parse(data), case .object(let object) = parsed,
              case .present(.string(let schema)) = object.get(Key.schema),
              schema.value == OperatingPhaseRecord.schema,
              case .present(.string(let phase)) = object.get(Key.phase),
              let setAt = integer(object.get(Key.setAtEpoch)),
              case .present(let untilValue) = object.get(Key.untilEpoch),
              let burstLength = integer(object.get(Key.burstLength))
        else { return .corrupt }
        let until: Int64?
        switch untilValue {
        case .null:
            until = nil
        case .number(let number):
            guard let value = number.int64Value else { return .corrupt }
            until = value
        default:
            return .corrupt
        }
        return .valid(OperatingPhaseRecord(phase: phase.value, setAtEpoch: setAt, untilEpoch: until,
                                           burstLengthSeconds: burstLength))
    }

    /// 정수 토큰만 받는다. 소수·지수 표기와 Int64 밖의 정수는 정수가 아니다.
    private static func integer(_ slot: Slot) -> Int64? {
        guard case .present(.number(let number)) = slot else { return nil }
        return number.int64Value
    }
}
