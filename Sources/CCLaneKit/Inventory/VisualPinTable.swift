import Foundation

/// 시각 고정 기록 하나에서 기증자 순위가 쓰는 필드. 검증이 이미 확인한 값이다.
struct VisualPinRecord: Equatable, Sendable {
    let runID: String
    /// 런의 시각 발행 단계가 고정한 레인 id, 곧 인벤토리 계정 id. 비어 있지 않다.
    let account: String
    /// 그 런의 디렉터리. `/` 로 시작한다.
    let runDirectory: String
    /// 기록을 쓴 시각. 형식 검사에만 쓰고 판정에는 쓰지 않는다.
    let pinnedAtEpoch: Int64
}

/// cc-cmds 게이트가 쓰는 시각 고정 기록 디렉터리를 **읽기 전용으로** 읽는다.
///
/// 시각 고정 기록은 살아 있는 런의 시각 발행 단계가 고정한 계정을 남긴다. 게이트가 라우터에 시각 발행 요청을 묻기
/// 전과 이관 grant 때 쓰고, 다음 쓰기가 끝난 런의 기록을 지운다. 본문 규칙의 권위는 cc-cmds
/// `plugins/cc-cmds/orchestrator/route.sh` 의 `visual-pin-put` 머리 주석이고, 이 판독은 그 주석을 따른다. 파일
/// 이름은 `<rt_enc(run_id)>.pin` 이고 본문은 `jq -c` 꼴의 JSON 객체 하나다. 두 레포의 시험이 바이트까지 같게
/// 쓰는 고정 예시:
///
/// ```json
/// {"schema":"cc-cmds-visual-pin v1","run_id":"20261022-5ac0f2a9","account":"u7","run_dir":"/Users/example/.local/state/cc-cmds/run/20261022-5ac0f2a9","pinned_at_epoch":1792682789}
/// ```
///
/// 생존은 보호 기록과 같은 런 디렉터리 규칙(``HaltHoldTable/isLive(runDirectory:)``)이다. 유효하지 않은 파일은
/// 그 파일만 건너뛴다 — 고정은 순위를 미는 것뿐이라, 깨진 기록 하나가 모든 고정을 끄면 안 된다. 쓰지도 지우지도
/// 않는다.
struct VisualPinTable: Sendable {
    static let schema = "cc-cmds-visual-pin v1"
    static let fileSuffix = ".pin"
    /// 기록 하나의 판독 상한. 본문은 짧은 필드 다섯 개라 이보다 크면 깨진 파일이다.
    static let readLimit = 64 * 1024

    let directory: URL

    init(directory: URL) {
        self.directory = directory
    }

    /// 살아 있는 시각 고정 기록. 디렉터리가 없으면 빈 목록, 디렉터리를 읽을 수 없으면 `nil` 이다.
    ///
    /// 쓰는 쪽의 임시 파일은 `.` 으로 시작하고 `.pin` 으로 끝나지 않으므로 나열에서 빠진다. 상한을 넘거나 읽지
    /// 못했거나 유효하지 않은 파일은 그 파일만 건너뛴다.
    func livePins() -> [VisualPinRecord]? {
        switch FileNode.at(directory) {
        case .absent:
            return []
        case .directory, .symlink:
            break
        case .unreadable, .regularFile, .other:
            return nil
        }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return nil }
        var pins: [VisualPinRecord] = []
        for name in names.sorted() where !name.hasPrefix(".") && name.hasSuffix(Self.fileSuffix) {
            guard case .contents(let data) = BoundedFileRead.read(directory.appendingPathComponent(name),
                                                                    limit: Self.readLimit),
                  let record = Self.parse(data), HaltHoldTable.isLive(runDirectory: record.runDirectory)
            else { continue }
            pins.append(record)
        }
        return pins
    }

    /// 본문 바이트를 기록으로. `schema` 가 일치하고, `run_id`·`account` 가 비지 않은 문자열이고, `run_dir` 가
    /// `/` 로 시작하는 문자열이고, `pinned_at_epoch` 가 정수여야 한다. 그 밖은 `nil`.
    static func parse(_ data: Data) -> VisualPinRecord? {
        guard case .object(let object)? = try? CanonJSON.parse(data),
              let schema = InventoryValidator.string(object, "schema"),
              InventoryValidator.scalars(schema) == InventoryValidator.scalars(Self.schema),
              let run = nonEmpty(object, "run_id"), let account = nonEmpty(object, "account"),
              let runDirectory = InventoryValidator.string(object, "run_dir"), runDirectory.hasPrefix("/"),
              case .present(.number(let pinned)) = object.get("pinned_at_epoch"), let pinnedAt = pinned.int64Value
        else { return nil }
        return VisualPinRecord(runID: run, account: account, runDirectory: runDirectory, pinnedAtEpoch: pinnedAt)
    }

    private static func nonEmpty(_ object: JSONObject, _ key: String) -> String? {
        guard let value = InventoryValidator.string(object, key), !value.isEmpty else { return nil }
        return value
    }
}
