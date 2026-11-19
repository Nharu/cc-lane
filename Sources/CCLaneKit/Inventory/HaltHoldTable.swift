import Foundation

/// 보호 기록 하나에서 기증자 순위가 쓰는 필드. 검증이 이미 확인한 값이다.
struct HaltHoldRecord: Equatable, Sendable {
    let runID: String
    let key: String
    /// 멈춘 시도의 계보. 판정에 쓰지 않으므로 문자열이 아니면 `nil` 이다.
    let lineage: String?
    /// 멈춘 시도가 받은 grant 의 계정 id. 비어 있지 않다.
    let account: String
    /// 그 grant 의 설정 디렉터리. `/` 로 시작한다.
    let configDir: String
    /// 판정에 쓰지 않으므로 문자열이 아니면 `nil` 이다.
    let sessionID: String?
    /// 멈춘 시도가 속한 런 디렉터리. `/` 로 시작한다.
    let runDirectory: String
    let haltedAtEpoch: Int64
}

/// cc-cmds 게이트가 쓰는 보호 기록 디렉터리를 **읽기 전용으로** 읽는다.
///
/// 보호 기록은 답을 기다리며 멈춘 무인 세션(답을 받고 재개를 기다리는 세션 포함)이 묶인 계정을 남긴다. 게이트의
/// 스테이지 감독자가 의도된 park 로 끝난 시도의 임대를 반납하기 전에 쓰고, 같은 키의 다음 시도가 뜨면 지운다.
/// 본문 규칙의 권위는 cc-cmds `plugins/cc-cmds/orchestrator/route.sh` 의 `halt-hold-put` 머리 주석이고, 이
/// 판독은 그 주석을 따른다. 파일 이름은 `<rt_enc(run_id)>+<rt_enc(key)>.hold` 이고 본문은 `jq -c` 꼴의 JSON
/// 객체 하나다. 두 레포의 시험이 바이트까지 같게 쓰는 고정 예시:
///
/// ```json
/// {"schema":"cc-cmds-hold v1","run_id":"20261022-5ac0f2a9","key":"D1","lineage":"B:D1#1","account":"u6","config_dir":"/Users/example/.claude-u6","session_id":"00000000-0000-4000-8000-000000000000","run_dir":"/Users/example/.local/state/cc-cmds/run/20261022-5ac0f2a9","halted_at_epoch":1792682789}
/// ```
///
/// 임대 표와 달리 유효하지 않은 파일은 그 파일만 건너뛰고 표 전체를 판정 불가로 만들지 않는다 — 보호는 순위를
/// 미는 것뿐이라, 깨진 기록 하나가 모든 보호를 끄거나 차용을 막으면 안 된다. 쓰지도 지우지도 않는다.
struct HaltHoldTable: Sendable {
    static let schema = "cc-cmds-hold v1"
    static let fileSuffix = ".hold"
    /// 기록 하나의 판독 상한. 본문은 짧은 필드 여덟 개라 이보다 크면 깨진 파일이다.
    static let readLimit = 64 * 1024

    let directory: URL

    init(directory: URL) {
        self.directory = directory
    }

    /// 살아 있는 보호 기록. 디렉터리가 없으면 빈 목록, 디렉터리를 읽을 수 없으면 `nil` 이다.
    ///
    /// 쓰는 쪽의 임시 파일은 `.` 으로 시작하고 `.hold` 로 끝나지 않으므로 나열에서 빠진다. 상한을 넘거나 읽지
    /// 못했거나 유효하지 않은 파일은 그 파일만 건너뛴다.
    func liveHolds() -> [HaltHoldRecord]? {
        switch FileNode.at(directory) {
        case .absent:
            return []
        case .directory, .symlink:
            break
        case .unreadable, .regularFile, .other:
            return nil
        }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return nil }
        var holds: [HaltHoldRecord] = []
        for name in names.sorted() where !name.hasPrefix(".") && name.hasSuffix(Self.fileSuffix) {
            guard case .contents(let data) = BoundedFileRead.read(directory.appendingPathComponent(name),
                                                                    limit: Self.readLimit),
                  let record = Self.parse(data), Self.isLive(record)
            else { continue }
            holds.append(record)
        }
        return holds
    }

    /// 본문 바이트를 기록으로. `schema` 가 일치하고, `run_id`·`key`·`account` 가 비지 않은 문자열이고,
    /// `config_dir`·`run_dir` 가 `/` 로 시작하는 문자열이고, `halted_at_epoch` 가 정수여야 한다. 그 밖은 `nil`.
    static func parse(_ data: Data) -> HaltHoldRecord? {
        guard case .object(let object)? = try? CanonJSON.parse(data),
              let schema = InventoryValidator.string(object, "schema"),
              InventoryValidator.scalars(schema) == InventoryValidator.scalars(Self.schema),
              let run = nonEmpty(object, "run_id"), let key = nonEmpty(object, "key"),
              let account = nonEmpty(object, "account"),
              let configDir = absolute(object, "config_dir"), let runDirectory = absolute(object, "run_dir"),
              case .present(.number(let halted)) = object.get("halted_at_epoch"), let haltedAt = halted.int64Value
        else { return nil }
        return HaltHoldRecord(runID: run, key: key, lineage: InventoryValidator.string(object, "lineage"),
                              account: account, configDir: configDir,
                              sessionID: InventoryValidator.string(object, "session_id"),
                              runDirectory: runDirectory, haltedAtEpoch: haltedAt)
    }

    /// 런 디렉터리가 디렉터리로 있고, 그 안의 `done` 표지가 없거나 크기 0 일 때만 산다. 런 디렉터리가 없으면
    /// 그 런은 끝났다 — 수거기는 종단으로 판정된 런만 지운다. 표지의 크기를 재지 못하면 보호하지 않는 쪽으로 읽는다.
    static func isLive(_ record: HaltHoldRecord) -> Bool {
        isLive(runDirectory: record.runDirectory)
    }

    /// 런 디렉터리 경로 하나로 낸 생존 판정. 보호 기록과 시각 고정 기록이 같은 규칙을 함께 쓴다.
    static func isLive(runDirectory: String) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: runDirectory, isDirectory: &isDirectory),
              isDirectory.boolValue
        else { return false }
        let done = URL(fileURLWithPath: runDirectory, isDirectory: true).appendingPathComponent("done").path
        guard FileManager.default.fileExists(atPath: done) else { return true }
        guard let size = (try? FileManager.default.attributesOfItem(atPath: done))?[.size] as? NSNumber else {
            return false
        }
        return size.int64Value == 0
    }

    private static func nonEmpty(_ object: JSONObject, _ key: String) -> String? {
        guard let value = InventoryValidator.string(object, key), !value.isEmpty else { return nil }
        return value
    }

    private static func absolute(_ object: JSONObject, _ key: String) -> String? {
        guard let value = InventoryValidator.string(object, key), value.hasPrefix("/") else { return nil }
        return value
    }
}
