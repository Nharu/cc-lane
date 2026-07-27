import Foundation

/// 단일 정규 감사 주체 enum — jsonl 행과 events ring 양쪽이 이 타입을 쓴다.
public enum AuditActor: String, Sendable, Codable, CaseIterable {
    case scheduler   // 앱 eval-loop 결정
    case menubar     // UI "지금 스왑"(메인 액터 출처)
    case cli         // cc-lane runBlocking(별도 프로세스, 탈출구)
    case keepWarm    // refresh(account) keep-warm
    case watchdog    // watchdog 개입("stuck since T, took action X")
}

/// jsonl 행과 T9의 ring 원소 둘 다 준수 → actor 필드를 구조적으로 보장.
public protocol AuditableEvent: Codable, Sendable {
    var ts: String { get }
    var actor: AuditActor { get }
    var event: String { get }
}

/// 감사 필드 값. 자연스러운 JSON으로 인/디코드된다(중첩 keyed 래핑 없이).
public indirect enum AuditValue: Codable, Sendable, Equatable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case null
    case array([AuditValue])
    case object([String: AuditValue])

    public init(from decoder: Decoder) throws {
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

    public func encode(to encoder: Encoder) throws {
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
public struct AuditRecord: AuditableEvent, Equatable {
    public let ts: String            // ISO-8601 UTC millis
    public let actor: AuditActor
    public let event: String
    public let pid: Int32            // actor+pid가 단일-추적 속성을 복원
    public let fields: [String: AuditValue]

    public init(ts: String, actor: AuditActor, event: String, pid: Int32, fields: [String: AuditValue]) {
        self.ts = ts
        self.actor = actor
        self.event = event
        self.pid = pid
        self.fields = fields
    }
}

/// append 입력 타입 — ts/pid를 담지 않는다(append가 주입 → AuditRecord). AuditRecord(영속 행)와 별개.
public struct AuditEvent: Sendable, Equatable {
    public let event: String
    public let actor: AuditActor
    public let fields: [String: AuditValue]

    public init(event: String, actor: AuditActor, fields: [String: AuditValue]) {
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
public struct BoundedRing<Element: Codable & Sendable>: Codable, Sendable {
    public let capacity: Int
    public private(set) var elements: [Element]   // oldest→newest, count ≤ capacity

    public init(capacity: Int = BoundedRing.defaultCapacity) {
        self.capacity = Self.clamp(capacity)
        self.elements = []
    }

    /// 디코드 시 불변식을 복원한다 — 디스크의 capacity가 음수·0일 수 있고 elements가 capacity보다
    /// 길게 저장돼 있을 수 있다. 그대로 받으면 타입이 주장하는 `count ≤ capacity`가 깨진 채 살아난다.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedCapacity = Self.clamp(try container.decode(Int.self, forKey: .capacity))
        let decodedElements = try container.decode([Element].self, forKey: .elements)
        self.capacity = decodedCapacity
        self.elements = decodedElements.count > decodedCapacity
            ? Array(decodedElements.suffix(decodedCapacity))
            : decodedElements
    }

    public mutating func append(_ e: Element) {
        elements.append(e)
        if elements.count > capacity {
            elements.removeFirst(elements.count - capacity)
        }
    }

    private static func clamp(_ capacity: Int) -> Int { max(1, capacity) }

    public static var defaultCapacity: Int { 128 }
}
