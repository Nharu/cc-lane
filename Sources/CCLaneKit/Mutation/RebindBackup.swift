import Foundation

/// 재바인딩 직전 레인 상태의 기록. 롤백이 되돌릴 대상이다.
///
/// **시크릿을 담지 않는다.** 되돌릴 자격 증명은 capture-out 이 이전 계정의 파킹 슬롯에 이미
/// 옮겨 두었으므로, 이 파일이 드는 것은 그 계정의 slug 와 설정 문서의 계정 키 스냅샷, 그리고
/// 롤백이 드리프트를 판정할 generation 쌍뿐이다.
struct RebindBackup: Equatable, Sendable {
    static let schemaVersion: Int64 = 1

    let lane: LaneID
    let previousSlug: AccountSlug
    let targetSlug: AccountSlug
    let generationBefore: Int64
    let generationAfter: Int64
    /// 재바인딩 직전 설정 문서의 계정 키.
    let snapshot: AccountSnapshot
    /// 롤백이 끝난 뒤의 generation. 같은 롤백이 반복돼도 두 번째 호출이 이 값을 보고 아무것도
    /// 하지 않는다 — 없으면 두 번째 호출이 첫 번째 롤백 자신을 드리프트로 읽는다.
    var restoredGeneration: Int64?
    /// 이 재결속이 어디까지 왔는지. 이 필드를 적지 않던 버전의 백업과 아직 착지하지 않은 재결속에는 없다.
    var phase: Phase? = nil

    enum Phase: String, Equatable, Sendable {
        /// 자격·문서·풀 바인딩이 모두 대상 계정으로 착지했다.
        case applied
        /// 롤백이 쓰기를 시작했다. 끝나면 `restoredGeneration` 을 적는 쓰기가 이 값을 비운다.
        case restoring
    }

    /// vault 백업 디렉터리 안의 레인별 파일. 레인당 마지막 재바인딩 하나만 남는다.
    static func file(in layout: VaultLayout, lane: LaneID) -> URL {
        layout.backupDir.appendingPathComponent("lane-\(lane.rawValue).rebind.json")
    }

    var value: JSONValue {
        var root = JSONObject()
        root.set("schema", .mint(Self.schemaVersion))
        root.set("lane", .mint(lane.rawValue))
        root.set("previousSlug", .mint(previousSlug.rawValue))
        root.set("targetSlug", .mint(targetSlug.rawValue))
        root.set("generationBefore", .mint(generationBefore))
        root.set("generationAfter", .mint(generationAfter))
        root.set("present", .object(snapshot.present))
        if let restoredGeneration {
            root.set("restoredGeneration", .mint(restoredGeneration))
        }
        if let phase {
            root.set("phase", .mint(phase.rawValue))
        }
        return .object(root)
    }

    func encoded() -> Data {
        CanonJSON.encodeToData(value, .pretty)
    }

    /// 읽기 전용 판독의 결과. 없음과 읽지 못함을 접지 않는다.
    enum Read: Equatable, Sendable {
        case absent
        case valid(RebindBackup)
        /// 있으나 읽지 못했거나 형이 맞지 않는다.
        case unreadable
    }

    /// 레인의 백업을 읽기만 한다. 쓰기 경로와 판정을 바꾸지 않는다.
    static func read(in layout: VaultLayout, lane: LaneID) -> Read {
        let url = file(in: layout, lane: lane)
        guard FileManager.default.fileExists(atPath: url.path) else { return .absent }
        guard let data = try? VaultFileIO.read(url), let backup = decode(data), backup.lane == lane else {
            return .unreadable
        }
        return .valid(backup)
    }

    /// 이 백업의 재결속이 끝났는가 — 롤백이 복원을 적었거나 착지가 적혔다. 롤백이 쓰기를 시작했으면 풀 바인딩이
    /// 아직 대상 계정이어도 끝나지 않은 것이다. 적힌 단계가 없으면 풀 바인딩이 대상 계정과 이 재결속의
    /// generation 으로 착지했는지로 정한다. 어느 쪽도 아니면 재결속이나 그 복원이 진행 중이거나 중단된 것이라
    /// 레인 슬롯의 자격이 어느 계정 것인지 정할 수 없다. 레인당 마지막 재결속 하나의 백업이 늘 남으므로, 백업이
    /// 있다는 것만으로는 진행 중이라고 읽지 않는다.
    func isSettled(binding: PoolFile.Binding?) -> Bool {
        if restoredGeneration != nil { return true }
        switch phase {
        case .restoring: return false
        case .applied: return true
        case nil: break
        }
        guard let binding else { return false }
        return binding.slug == targetSlug.rawValue && binding.generation == generationAfter
    }

    static func decode(_ data: Data) -> RebindBackup? {
        guard let tree = try? CanonJSON.parse(data),
              case .object(let root) = tree,
              PoolFileCodec.int(root, "schema") == schemaVersion,
              let laneRaw = PoolFileCodec.string(root, "lane"), let lane = LaneID(rawValue: laneRaw),
              let previousRaw = PoolFileCodec.string(root, "previousSlug"), let previous = AccountSlug(previousRaw),
              let targetRaw = PoolFileCodec.string(root, "targetSlug"), let target = AccountSlug(targetRaw),
              let before = PoolFileCodec.int(root, "generationBefore"),
              let after = PoolFileCodec.int(root, "generationAfter"),
              case .present(.object(let present)) = root.get("present"),
              present.keys.allSatisfy(AccountKeys.contains)
        else { return nil }
        var restored: Int64?
        if root.contains("restoredGeneration") {
            guard let value = PoolFileCodec.int(root, "restoredGeneration") else { return nil }
            restored = value
        }
        var phase: Phase?
        if root.contains("phase") {
            guard let value = PoolFileCodec.string(root, "phase").flatMap(Phase.init(rawValue:)) else { return nil }
            phase = value
        }
        return RebindBackup(lane: lane, previousSlug: previous, targetSlug: target,
                            generationBefore: before, generationAfter: after,
                            snapshot: AccountSnapshot(present: present), restoredGeneration: restored, phase: phase)
    }
}

/// 레인 설정 문서의 읽기·쓰기.
///
/// 쓰기는 같은 디렉터리의 임시 파일에 쓰고 **원래 모드를 옮긴 뒤** `rename(2)` 로 덮는다. 이
/// 문서는 CLI 의 것이라 모드도 CLI 가 정한 값이며, vault 파일처럼 이쪽의 모드로 바꾸지 않는다.
enum LaneDocumentIO {
    static func read(_ url: URL) throws(RebindMechanismError) -> JSONObject {
        guard let data = try? Data(contentsOf: url) else { throw .documentUnreadable(path: url.path) }
        guard let tree = try? CanonJSON.parse(data), case .object(let object) = tree else {
            throw .documentUnparsable(path: url.path)
        }
        return object
    }

    static func write(_ document: JSONObject, to url: URL) throws(RebindMechanismError) {
        let mode = (try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?
            .intValue ?? VaultLayout.fileMode
        let temp = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).cc-lane-\(UUID().uuidString)")
        do {
            try CanonJSON.encodeToData(.object(document), .pretty).write(to: temp)
            try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: mode)], ofItemAtPath: temp.path)
        } catch {
            try? FileManager.default.removeItem(at: temp)
            throw .documentWriteFailed(path: url.path)
        }
        if FileOps.rename(temp, to: url) != nil {
            try? FileManager.default.removeItem(at: temp)
            throw .documentWriteFailed(path: url.path)
        }
    }

    /// 문서가 가리키는 계정의 uuid. 없으면 빈 문자열이다 — 로그인하지 않은 레인의 정상 상태다.
    static func accountUuid(of document: JSONObject) -> String {
        guard case .present(.object(let account)) = document.get("oauthAccount"),
              case .present(.string(let uuid)) = account.get("accountUuid")
        else { return "" }
        return uuid.value
    }
}
