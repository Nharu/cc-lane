import Foundation

/// 삽입 순서를 보존하는 JSON 객체. Python dict의 삽입 시맨틱을 재현한다:
/// 존재하는 키 갱신은 제자리, 새 키는 꼬리, 삭제는 제거. 삭제 후 재삽입한 키는 원래 슬롯이
/// 아니라 꼬리로 간다 — Python dict와 동일하며, 원래 슬롯을 기억하는 "더 똑똑한" 맵은
/// 오히려 원본 바이트 동일성을 깬다.
///
/// **중첩 변형은 write-back이 필요하다(값 타입 함정).** 이 타입은 구조체이므로 `get`으로 꺼낸
/// 중첩 객체는 **복사본**이다. 꺼내서 고치기만 하고 부모에 다시 넣지 않으면 그 수정은 조용히
/// 사라지며, 컴파일 에러도 런타임 경고도 없다:
///
/// ```swift
/// // 잘못됨 — inner 수정이 사라진다
/// if case .present(.object(var inner)) = parent.get("profile") { inner.set("k", v) }
/// // 올바름 — 부모에 되쓴다
/// if case .present(.object(var inner)) = parent.get("profile") {
///     inner.set("k", v)
///     parent.set("profile", .object(inner))
/// }
/// ```
struct JSONObject: Equatable, Sendable {
    /// 순서 보존 엔트리. 명목 타입으로 둔다 — 튜플은 `Equatable`을 준수할 수 없어
    /// `[(JSONKey, JSONValue)]`로 두면 상위 타입들의 자동 합성 동등 비교가 전부 깨진다.
    struct Entry: Equatable, Sendable {
        let key: JSONKey
        var value: JSONValue
    }

    /// 삽입 순서 엔트리. 동등 비교는 이 배열의 위치별 비교이므로 순서 민감이다.
    var entries: [Entry]
    /// 이름 → `entries` 인덱스(O(1) 조회). `entries`의 파생값이라 동등 비교에 함께 들어가도 무해.
    var index: [String: Int]

    init() {
        entries = []
        index = [:]
    }
}

extension JSONObject {
    var count: Int { entries.count }

    /// 삽입 순서의 키 이름들.
    var keys: [String] { entries.map(\.key.name) }

    func contains(_ name: String) -> Bool { index[name] != nil }

    /// 키 조회. 키가 없으면 `.absent`, JSON null이면 `.present(.null)`.
    func get(_ name: String) -> Slot {
        guard let i = index[name] else { return .absent }
        return .present(entries[i].value)
    }

    /// 값을 설정한다. 존재하는 키면 제자리 갱신(위치·기존 키 바이트 유지), 없으면 꼬리 삽입.
    ///
    /// **새 키는 항상 정규 이스케이프로 mint되며, 이 변형 API로는 특정 소스 철자를 지정해 삽입할
    /// 수 없다.** 예컨대 이름에 `é`가 든 키를 넣으면 이스케이퍼가 정한 철자 — 리터럴 UTF-8 2바이트
    /// `c3 a9` — 로만 방출된다. 같은 이름을 백슬래시-u 이스케이프 6바이트로 적어 넣는 것은 이
    /// 함수로 불가능하며, 소스 철자를 보존해야 하는 파서만 `insertRawKey`를 쓴다.
    ///
    /// 이 패키지에는 라이브러리 프로덕트가 없어 모듈 전체가 `internal`이므로, 두 경로를 가르는
    /// 것은 접근 수준이 아니라 **이름과 이 문서**다 — `insertRawKey`는 파서 전용이라고 자기
    /// 문서에 적혀 있고 파서 밖에서 부르는 코드는 없다.
    mutating func set(_ name: String, _ value: JSONValue) {
        if let i = index[name] {
            entries[i].value = value
        } else {
            index[name] = entries.count
            entries.append(Entry(key: JSONKey(minting: name), value: value))
        }
    }

    /// 키를 JSON null 값으로 설정한다. `set(name, .null)`과 기능은 같지만 호출부에서 "이 키를
    /// null 값으로 설정"을 명시적·greppable하게 만들어, null을 absent로 뭉개는 실수를 막는다.
    mutating func setNull(_ name: String) {
        set(name, .null)
    }

    /// 키를 삭제한다. 삭제됐으면 true. 삭제 후 뒤쪽 인덱스를 재빌드한다.
    @discardableResult
    mutating func remove(_ name: String) -> Bool {
        guard let i = index[name] else { return false }
        entries.remove(at: i)
        rebuildIndex()
        return true
    }

    /// 파서 전용: 넘어온 `JSONKey`(원본 키 바이트 보존)를 그대로 써서 삽입한다. 변형 API인 `set`이
    /// 키를 mint하는 것과 달리 여기서는 소스 키 바이트를 잃지 않는다 — **소스 철자를 지정해
    /// 키를 넣을 수 있는 유일한 경로다**. 같은 3규칙(제자리 갱신·꼬리 삽입)이 적용되므로 중복
    /// 키는 첫 위치·마지막 값으로 수렴한다. 이때 **살아남는 것은 첫 키의 철자**라, 두 중복 키의
    /// 소스 철자가 다르면 재방출 바이트가 원본과 달라진다.
    mutating func insertRawKey(_ key: JSONKey, _ value: JSONValue) {
        if let i = index[key.name] {
            entries[i].value = value
        } else {
            index[key.name] = entries.count
            entries.append(Entry(key: key, value: value))
        }
    }

    private mutating func rebuildIndex() {
        index.removeAll(keepingCapacity: true)
        for (i, e) in entries.enumerated() {
            index[e.key.name] = i
        }
    }
}
