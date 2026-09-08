import Foundation

/// 계정 스코프 17키의 스냅샷.
///
/// 포맷은 `{"schema":1,"present":{…}}` 이고 `present` 는 **존재하는 키만** 담는다 — 값이 JSON
/// null 인 것도 담는다. 부재는 `정규 목록 \ present.keys` 로 도출되므로 센티넬이 필요 없고
/// absent 와 null 이 뭉개지지 않는다. 그 구별이 이 스냅샷의 존재 이유다: 오라클의 정답에서
/// present-null 은 *값*이라 계정과 함께 이동하고, 부재는 이동이 아니라 제거다.
///
/// 인코드·디코드는 전부 `CanonJSON` 을 통한다. 표준 `Codable` 은 absent 와 null 을 뭉개므로
/// 이 타입에는 쓸 수 없다.
struct AccountSnapshot: Equatable, Sendable {
    static let schemaVersion: Int64 = 1

    /// 존재하는 키 → 값. 삽입 순서는 정규 목록 순서다.
    private(set) var present: JSONObject

    init(present: JSONObject = JSONObject()) {
        self.present = present
    }
}

extension AccountSnapshot {
    /// 문서에서 17키를 캡처한다.
    ///
    /// **keychain 을 만지지 않는다.** 이 함수도, 이 함수를 감싼 저장 경로도 시크릿 store 를
    /// 추상한 프로토콜을 인자로 받지 않으므로, 읽기 전용 캡처가 라이브 슬롯을 만드는 일은 서명
    /// 수준에서 불가능하다.
    ///
    /// 그 이름을 여기 문면으로 적지 않는 것은 우연이 아니다 — 이 성질을 지키는 소스 레벨 게이트가
    /// 이 디렉터리의 파일 전체 문자열을 훑으므로, 주석이 그 이름을 담으면 게이트가 주석에 걸린다.
    static func capture(from document: JSONObject) -> AccountSnapshot {
        var present = JSONObject()
        for key in AccountKeys.canonical {
            if case .present(let value) = document.get(key) {
                present.set(key, value)
            }
        }
        return AccountSnapshot(present: present)
    }

    /// 스냅샷을 문서에 적용한다. `present` 키는 설정하고 부재 키는 제거한다.
    ///
    /// **17키 밖의 키는 건드리지 않는다.** 레인 스코프 generation 키가 계정과 함께 움직이지
    /// 않는다는 성질이 여기에 걸려 있다 — 이 함수가 정규 목록만 순회하므로 그 키는 순회에
    /// 들어오지 않는다.
    ///
    /// 재추가되는 키는 원래 슬롯이 아니라 **꼬리**로 간다. 그것이 동결 도구의 순서 시맨틱이며,
    /// 원래 슬롯을 기억하는 「더 똑똑한」 복원은 오히려 오라클과 갈라진다.
    func restore(into document: JSONObject) -> JSONObject {
        var out = document
        for key in AccountKeys.canonical {
            switch present.get(key) {
            case .present(let value): out.set(key, value)
            case .absent: out.remove(key)
            }
        }
        return out
    }

    /// 이 키가 스냅샷 안에서 어떤 상태인지.
    func slot(_ key: String) -> Slot {
        present.get(key)
    }

    /// 직렬화 트리.
    var value: JSONValue {
        var root = JSONObject()
        root.set("schema", .mint(Self.schemaVersion))
        root.set("present", .object(present))
        return .object(root)
    }

    /// 파일에 쓸 바이트. 사람이 읽고 diff 하는 파일이라 pretty 다.
    func encoded() -> Data {
        CanonJSON.encodeToData(value, .pretty)
    }

    /// 바이트에서 스냅샷을 읽는다.
    ///
    /// 정규 목록 밖의 키를 거부하는 것이 이 디코더의 방어다 — 레인 스코프 키가 어떤 경로로든
    /// 스냅샷 파일에 들어와 있으면 복원이 그것을 계정과 함께 옮기게 되므로, 조용히 무시하지 않고
    /// 시끄럽게 실패한다.
    static func decode(_ data: Data) throws(AccountSnapshotError) -> AccountSnapshot {
        guard let tree = try? CanonJSON.parse(data) else { throw .parseFailed }
        guard case .object(let root) = tree else { throw .notAnObject }
        guard case .present(.number(let schema)) = root.get("schema"),
              schema.int64Value == schemaVersion
        else {
            throw .schemaMismatch
        }
        guard case .present(.object(let present)) = root.get("present") else {
            throw .presentNotAnObject
        }
        for key in present.keys where !AccountKeys.contains(key) {
            throw .keyOutsideCanonicalList(key)
        }
        return AccountSnapshot(present: present)
    }
}

/// 스냅샷 디코드 실패.
enum AccountSnapshotError: Error, Equatable, Sendable {
    case parseFailed
    case notAnObject
    case schemaMismatch
    case presentNotAnObject
    case keyOutsideCanonicalList(String)
}
