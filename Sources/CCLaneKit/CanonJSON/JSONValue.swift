import Foundation

// CanonJSON 값 모델.
//
// 스칼라 리프(문자열·숫자)는 파싱된 원본 바이트 슬라이스를 그대로 보관하고 그대로
// 재방출한다. 그래서 무변경 키의 바이트 충실은 우리 이스케이퍼/포매터가 Python과
// 일치하느냐가 아니라 raw 보존이라는 구조로 보장된다. 우리가 실제로 포맷하는 값은
// 우리가 mint하는 것뿐이다.

// MARK: - JSONValue

/// 파싱·생성된 JSON 값. 부재(absent)는 여기 있지 않고 조회 반환 타입 ``Slot``에 산다 —
/// 부재를 값 케이스로 두면 모든 패턴 매치가 null과 absent를 구별해야 하고, 한 곳이라도
/// 잊으면 null을 absent로 조용히 뭉갠다.
public enum JSONValue: Equatable, Sendable {
    case object(JSONObject)
    case array([JSONValue])
    case string(JSONString)
    case number(JSONNumber)
    case bool(Bool)
    case null
}

extension JSONValue {
    /// 새 Int64 값을 생성한다. 방출 시 `Int64.description`으로 포맷된다(범위 내 Python int repr와 동일).
    public static func mint(_ value: Int64) -> JSONValue { .number(JSONNumber(minting: value)) }
    /// 새 문자열 값을 생성한다. 방출 시 이스케이퍼를 거친다.
    public static func mint(_ value: String) -> JSONValue { .string(JSONString(minting: value)) }
    /// 새 bool 값을 생성한다.
    public static func mint(_ value: Bool) -> JSONValue { .bool(value) }
    /// JSON null 값. (부재가 아니라 존재하는 null.)
    public static var mintNull: JSONValue { .null }
}

// MARK: - JSONString

/// JSON 문자열. 파싱된 raw 토큰(따옴표 포함 전체 바이트) 또는 생성된 Swift 문자열.
///
/// 동등성은 **디코드된 값** 기준이다 — 같은 값이면 raw든 minted든 같게 본다. 이는
/// 소비자가 넣으려는 값이 이미 있는 값과 같은지(= no-op churn 여부)를 판단할 수 있게 한다.
///
/// **동등성 기준은 세 리프 타입에서 의도적으로 비대칭이다**: `JSONString`·``JSONKey``는 값(이름)
/// 기준이라 raw와 minted가 같을 수 있는 반면, ``JSONNumber``는 provenance 기준이라
/// `raw("42") != minted(42)`다. 숫자만 다른 이유는 그 타입 문서에 있다 — by-value 동등이 초-Int64
/// 토큰과 float 표기 차이에서 잘 정의되지 않기 때문이며, 이 비대칭은 동결 계약의 일부다.
public struct JSONString: Equatable, Sendable {
    enum Storage: Sendable {
        /// 파싱된 원본 토큰 바이트(따옴표 포함) + 편의용 디코드 문자열. 방출 authoritative는 토큰.
        case raw(token: [UInt8], decoded: String)
        /// 생성된 값. 방출 시 이스케이프·따옴표를 붙인다.
        case minted(String)
    }
    let storage: Storage

    /// 새 문자열 값을 생성한다.
    public init(minting value: String) { storage = .minted(value) }

    /// 파서 전용: 원본 토큰 바이트와 디코드 문자열을 함께 보관한다.
    init(rawToken: [UInt8], decoded: String) { storage = .raw(token: rawToken, decoded: decoded) }

    /// 디코드된 문자열 값(키 조회·편의용).
    public var value: String {
        switch storage {
        case .raw(_, let decoded): return decoded
        case .minted(let s): return s
        }
    }

    /// 방출용 원본 토큰 바이트(따옴표 포함). 생성된 값이면 nil.
    var rawTokenBytes: [UInt8]? {
        switch storage {
        case .raw(let token, _): return token
        case .minted: return nil
        }
    }

    public static func == (lhs: JSONString, rhs: JSONString) -> Bool { lhs.value == rhs.value }
}

// MARK: - JSONNumber

/// JSON 숫자. 파싱된 raw 토큰 바이트 또는 생성된 Int64.
///
/// 동등성은 **저장소(provenance)** 기준이다 — raw는 원본 바이트로, minted는 Int64로 비교하며
/// raw와 minted는 서로 다르다. 숫자의 by-value 동등은 초-Int64 raw 토큰이나 float 표기
/// 차이(`1e-07` vs `0.0000001`)에서 잘 정의되지 않으므로 provenance 기준으로 못박는다.
///
/// 따라서 ``JSONString``·``JSONKey``(값·이름 기준)와 **의도적으로 비대칭**이다: 문자열은
/// `raw == minted`가 가능하지만 숫자는 `raw("42") != minted(42)`다. 이 차이는 동결 계약의
/// 일부이며, 숫자에 대해 "같은 값인가"를 묻고 싶은 소비자는 `int64Value`를 직접 비교해야 한다.
public struct JSONNumber: Equatable, Sendable {
    enum Storage: Equatable, Sendable {
        /// 파싱된 원본 숫자 바이트. 초-Int64 정수·float·지수 표기를 손실 없이 실어 나른다.
        case raw([UInt8])
        /// 생성된 Int64. 방출 시 `Int64.description`.
        case minted(Int64)
    }
    let storage: Storage

    /// 새 Int64 값을 생성한다. (숫자 생성 경로는 Int64 전용 — 어떤 필드도 분수가 아니다.)
    public init(minting value: Int64) { storage = .minted(value) }

    /// 파서 전용: 원본 숫자 바이트를 보관한다.
    init(rawToken: [UInt8]) { storage = .raw(rawToken) }

    /// best-effort Int64 읽기. 초-Int64 정수나 float 토큰이면 nil. 방출 경로엔 절대 없다.
    public var int64Value: Int64? {
        switch storage {
        case .minted(let v): return v
        case .raw(let bytes): return Int64(String(decoding: bytes, as: UTF8.self))
        }
    }

    /// best-effort Double 읽기. 방출 경로엔 절대 없다.
    public var doubleValue: Double? {
        switch storage {
        case .minted(let v): return Double(v)
        case .raw(let bytes): return Double(String(decoding: bytes, as: UTF8.self))
        }
    }

    /// 방출용 원본 토큰 바이트. 생성된 값이면 nil.
    var rawTokenBytes: [UInt8]? {
        switch storage {
        case .raw(let bytes): return bytes
        case .minted: return nil
        }
    }

    /// 방출용 생성 Int64. 파싱된 값이면 nil.
    var mintedInt64: Int64? {
        switch storage {
        case .minted(let v): return v
        case .raw: return nil
        }
    }
}

// MARK: - JSONKey

/// 객체 키. 파싱된 raw 토큰(따옴표 포함) 또는 생성된 이름.
///
/// 동등성·해시는 **디코드된 이름** 기준이다(조회용) — ``JSONString``과 같은 쪽이고
/// ``JSONNumber``(provenance 기준)와는 비대칭이다. 방출은 raw 토큰이 있으면 그 바이트를,
/// 없으면 이름을 이스케이프·따옴표해서 낸다. 즉 **이름이 같으면 철자가 달라도 동등**이며,
/// 중복 키 dedup에서 살아남는 것은 첫 키의 철자다.
public struct JSONKey: Hashable, Sendable {
    enum Storage: Sendable {
        case raw(token: [UInt8], name: String)
        case minted(String)
    }
    let storage: Storage

    /// 새 키를 생성한다(공개 변형 API가 쓰는 경로).
    public init(minting name: String) { storage = .minted(name) }

    /// 파서 전용: 원본 키 토큰 바이트와 디코드 이름을 보관한다.
    init(rawToken: [UInt8], name: String) { storage = .raw(token: rawToken, name: name) }

    /// 디코드된 키 이름.
    public var name: String {
        switch storage {
        case .raw(_, let name): return name
        case .minted(let name): return name
        }
    }

    /// 방출용 원본 키 토큰 바이트(따옴표 포함). 생성된 키면 nil.
    var rawTokenBytes: [UInt8]? {
        switch storage {
        case .raw(let token, _): return token
        case .minted: return nil
        }
    }

    public static func == (lhs: JSONKey, rhs: JSONKey) -> Bool { lhs.name == rhs.name }
    public func hash(into hasher: inout Hasher) { hasher.combine(name) }
}

// MARK: - Slot

/// 키 조회 결과. `absent`는 키가 없음(`contains == false`), `present(.null)`은 키가 JSON null
/// 값으로 존재함을 뜻한다. 이 둘을 서로 다른 케이스로 강제해 null을 absent로 뭉개는 실수를
/// 작성 불가능하게 만든다.
public enum Slot: Equatable, Sendable {
    case present(JSONValue)
    case absent
}
