import Foundation

/// 차용 스위치 쓰기의 실패. 어느 경우에도 파일은 그대로다.
package enum BorrowSwitchError: Error, Equatable, Sendable {
    /// 파일은 있으나 JSON 객체가 아니다. 되쓰면 사용자가 반쯤 고친 문서를 덮으므로 쓰지 않는다.
    case notAJSONObject
    case readFailed(String)
    case writeFailed(String)
}

/// 정책 설정 파일의 최상위 `borrow` 객체 코덱.
///
/// 해석은 「명시적 `true` 만 켜짐」이다 — `{"borrow": {"enabled": true}}` 만 켜짐이고, 키가 없거나 형식이
/// 틀리거나 파일이 없거나 읽지 못하면 꺼짐이다. 그래서 머지 상태의 기본은 꺼짐이다.
///
/// 이 파일에는 기록자가 여럿이다(편집기의 사용자, 메뉴바 토글). 쓰기는 디스크에서 새로 읽은 문서에서
/// `borrow.enabled` 하나만 바꾸고 나머지 키를 모두 보존해 원자적으로 되쓴다.
package struct BorrowSwitch: Sendable {
    package let file: URL

    static let key = "borrow"
    static let enabledKey = "enabled"

    package init(file: URL) {
        self.file = file
    }

    /// 매번 디스크에서 새로 읽는다.
    package func isEnabled() -> Bool {
        guard let data = try? StoreIO.readData(at: file) else { return false }
        return Self.isEnabled(data)
    }

    static func isEnabled(_ data: Data) -> Bool {
        guard case .object(let root)? = try? CanonJSON.parse(data),
              case .present(.object(let borrow)) = root.get(key),
              case .present(.bool(true)) = borrow.get(enabledKey)
        else { return false }
        return true
    }

    /// `borrow.enabled` 를 바꾼다. 파일이 없으면 그 키 하나짜리 문서를 만든다. `borrow` 가 객체가 아니면
    /// 객체로 바꾸고, 객체면 그 안의 다른 키도 보존한다.
    package func setEnabled(_ enabled: Bool) throws(BorrowSwitchError) {
        var root = JSONObject()
        let existing: Data?
        do {
            existing = try StoreIO.readData(at: file)
        } catch {
            throw .readFailed(String(describing: error))
        }
        if let existing {
            guard case .object(let parsed)? = try? CanonJSON.parse(existing) else { throw .notAJSONObject }
            root = parsed
        }
        var borrow = JSONObject()
        if case .present(.object(let current)) = root.get(Self.key) { borrow = current }
        borrow.set(Self.enabledKey, .mint(enabled))
        root.set(Self.key, .object(borrow))
        var bytes = CanonJSON.encode(.object(root), .pretty)
        bytes.append(0x0A)
        do {
            try StoreIO.writeAtomic(Data(bytes), to: file, permissions: .ownerReadWrite)
        } catch {
            throw .writeFailed(String(describing: error))
        }
    }
}
