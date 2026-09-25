import Foundation

/// 단일 정규 감사 주체 enum — jsonl 행과 events ring 양쪽이 이 타입을 쓴다.
package enum AuditActor: String, Sendable, Codable, CaseIterable {
    case scheduler   // 앱 eval-loop 결정
    case menubar     // UI "지금 스왑"(메인 액터 출처)
    case cli         // cc-lane runBlocking(별도 프로세스, 탈출구)
    case keepWarm    // refresh(account) keep-warm
    case watchdog    // watchdog 개입("stuck since T, took action X")
    /// 사람 동의 없이 파이프라인이 실행한 변형. 가장 무거운 변형이 감사 로그에서 사람이 친 것과
    /// **같은 토큰으로 남아서는 안 된다** — 사후 판독은 행위자 토큰 말고 무인 여부를 복원할 수단이 없다.
    case unattended

    /// 사람이 직접 촉발한 변형인가.
    ///
    /// **`default:` 를 두지 않는다.** 행위자를 하나 더하면 이 스위치가 컴파일 에러가 되어 새 행위자의
    /// 사람 여부를 반드시 정하게 된다. `default:` 가 있으면 새 행위자가 조용히 "사람 아님"으로 접혀
    /// 감사 판독이 거짓을 말한다.
    package var isHumanInitiated: Bool {
        switch self {
        case .menubar, .cli:
            return true
        case .scheduler, .keepWarm, .watchdog, .unattended:
            return false
        }
    }
}

/// jsonl 행과 T9의 ring 원소 둘 다 준수 → actor 필드를 구조적으로 보장.
package protocol AuditableEvent: Codable, Sendable {
    var ts: String { get }
    var actor: AuditActor { get }
    var event: String { get }
}

/// 감사 필드 값. 자연스러운 JSON으로 인/디코드된다(중첩 keyed 래핑 없이).
package indirect enum AuditValue: Codable, Sendable, Equatable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case null
    case array([AuditValue])
    case object([String: AuditValue])

    package init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null; return }
        if let b = try? container.decode(Bool.self) { self = .bool(b); return }
        if let i = try? container.decode(Int.self) { self = .int(i); return }
        if let d = try? container.decode(Double.self) { self = .double(d); return }
        if let s = try? container.decode(String.self) { self = .string(s); return }
        if let a = try? container.decode([AuditValue].self) { self = .array(a); return }
        if let o = try? container.decode([String: AuditValue].self) { self = .object(o); return }
        throw DecodingError.dataCorruptedError(in: container, debugDescription: "unrecognized AuditValue")
    }

    package func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let s): try container.encode(s)
        case .int(let i): try container.encode(i)
        case .double(let d): try container.encode(d)
        case .bool(let b): try container.encode(b)
        case .null: try container.encodeNil()
        case .array(let a): try container.encode(a)
        case .object(let o): try container.encode(o)
        }
    }
}

/// 영구 추적 행(줄당 JSON 객체 하나). ts/pid는 append가 내부 주입한다.
package struct AuditRecord: AuditableEvent, Equatable {
    package let ts: String            // ISO-8601 UTC millis
    package let actor: AuditActor
    package let event: String
    package let pid: Int32            // actor+pid가 단일-추적 속성을 복원
    package let fields: [String: AuditValue]

    package init(ts: String, actor: AuditActor, event: String, pid: Int32, fields: [String: AuditValue]) {
        self.ts = ts
        self.actor = actor
        self.event = event
        self.pid = pid
        self.fields = fields
    }
}

/// append 입력 타입 — ts/pid를 담지 않는다(append가 주입 → AuditRecord). AuditRecord(영속 행)와 별개.
package struct AuditEvent: Sendable, Equatable {
    package let event: String
    package let actor: AuditActor
    package let fields: [String: AuditValue]

    package init(event: String, actor: AuditActor, fields: [String: AuditValue]) {
        self.event = event
        self.actor = actor
        self.fields = fields
    }
}

/// 유계 ring — durable 안에서 round-trip(Codable). 가득 차면 oldest를 드롭한다.
///
/// `capacity`는 **클램프**한다(트랩하지 않는다). 이 값은 디스크의 durable에서 디코드돼 들어오므로
/// `precondition`으로 막으면 손상된 durable이 곧바로 크래시가 되어, 손상은 저하로 처리한다는
/// 규율을 정면으로 어긴다.
package struct BoundedRing<Element: Codable & Sendable>: Codable, Sendable {
    package let capacity: Int
    package private(set) var elements: [Element]   // oldest→newest, count ≤ capacity

    package init(capacity: Int = BoundedRing.defaultCapacity) {
        self.capacity = Self.clamp(capacity)
        self.elements = []
    }

    /// 디코드 시 불변식을 복원한다 — 디스크의 capacity가 음수·0일 수 있고 elements가 capacity보다
    /// 길게 저장돼 있을 수 있다. 그대로 받으면 타입이 주장하는 `count ≤ capacity`가 깨진 채 살아난다.
    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedCapacity = Self.clamp(try container.decode(Int.self, forKey: .capacity))
        let decodedElements = try container.decode([Element].self, forKey: .elements)
        self.capacity = decodedCapacity
        self.elements = decodedElements.count > decodedCapacity
            ? Array(decodedElements.suffix(decodedCapacity))
            : decodedElements
    }

    package mutating func append(_ e: Element) {
        elements.append(e)
        if elements.count > capacity {
            elements.removeFirst(elements.count - capacity)
        }
    }

    private static func clamp(_ capacity: Int) -> Int { max(1, capacity) }

    package static var defaultCapacity: Int { 128 }
}
