import Testing
import Foundation
@testable import CCLaneKit

/// 인벤토리 시험의 임시 홈. HOME·XDG 루트가 전부 이 디렉터리 아래이므로 어떤 경로도 사용자의 실제
/// 인벤토리·설정 디렉터리·키체인에 닿지 않는다. 공유 원본 여섯 항목을 갖춰 둔다 — 준비한 계정이
/// 드리프트 없이 끝나야 드리프트 시험이 하나의 원인만 본다.
struct InventoryFixture {
    let home: String
    let environment: InventoryEnvironment
    /// 고정 시계. `added_at` 을 바이트로 단언하기 위해서다.
    static let clock = Date(timeIntervalSince1970: 1_790_416_800) // 2026-09-26T10:00:00Z
    /// 라우터 지문 꼴(`TZ=UTC0` 의 `ps -o lstart=`).
    static let fingerprint = "Fri Sep  4 00:35:25 2026"
    /// 고정 부팅 시각. 임대 파일의 mtime 을 이 앞뒤로 놓아 부팅 이전 파일 처분을 시험한다.
    static let bootEpoch: Int64 = 1_790_000_000

    init(trash: FixtureTrash) throws {
        let root = testTemporaryRoot
            .appendingPathComponent("cc-lane-inventory-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        trash.track(root)
        home = root.path
        environment = try InventoryEnvironment.resolve(home: home, xdgConfigHome: nil, xdgStateHome: nil)
        let layout = AccountHomeLayout(home: root)
        try FileManager.default.createDirectory(at: layout.sharedRoot, withIntermediateDirectories: true)
        for item in SharedItem.allCases {
            switch item {
            case .claudeMD, .settingsJSON:
                try Data("source \(item.fileName)\n".utf8).write(to: layout.source(item))
            case .skills, .commands, .agents, .plugins:
                try FileManager.default.createDirectory(at: layout.source(item), withIntermediateDirectories: true)
            }
        }
    }

    func lifecycle(_ probe: FakeProcessProbe = FakeProcessProbe()) -> AccountLifecycle {
        AccountLifecycle(environment: environment, probe: probe, now: { Self.clock }, bootEpoch: { Self.bootEpoch })
    }

    var prefix: String { environment.configDirPrefix }
    var inventory: URL { environment.inventoryFile }

    func accountDirectory(_ id: String) -> String { prefix + id }

    func write(_ text: String) throws {
        try FileManager.default.createDirectory(at: environment.inventoryDirectory, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: inventory)
    }

    func bytes() throws -> Data? {
        try StoreIO.readData(at: inventory)
    }

    func root() throws -> JSONValue {
        try CanonJSON.parse(try #require(try bytes()))
    }

    func permissions(_ path: String) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        return try #require(attributes[.posixPermissions] as? NSNumber).intValue
    }

    /// 라우터가 실제로 쓰는 모양의 임대 파일 하나. 파일 이름은 라우터 키(`<enc(run)>+<enc(lineage)>.lease`)다.
    @discardableResult
    func writeLease(run: String, lineage: String, configDir: String, holders: [(pid: Int, fp: String)],
                    kind: String = "grant", account: String = "work") throws -> URL {
        let leases = environment.leasesDirectory
        try FileManager.default.createDirectory(at: leases, withIntermediateDirectories: true)
        let file = leases.appendingPathComponent(RouterLeaseTable.key(run: run, lineage: lineage) + ".lease")
        try Data((Self.leaseRecord(run: run, lineage: lineage, configDir: configDir, holders: holders,
                                   kind: kind, account: account) + "\n").utf8).write(to: file)
        return file
    }

    /// 라우터 기록 생성기가 내는 필드 집합과 순서. `grant` 는 `route.sh` 의 `rt_rec_new`, `wait` 는
    /// `rt_wait_record` 의 모양이다(`jq -c` 한 줄).
    static func leaseRecord(run: String, lineage: String, configDir: String, holders: [(pid: Int, fp: String)],
                            kind: String = "grant", account: String = "work") -> String {
        let holderJSON = holders.map { "{\"pid\":\($0.pid),\"fp\":\"\($0.fp)\"}" }.joined(separator: ",")
        let head = "{\"schema\":\"cc-cmds-lease v1\",\"kind\":\"\(kind)\",\"run_id\":\"\(run)\",\"lineage\":\"\(lineage)\","
            + "\"nonce\":\"7f3c9a1e5b2d4c6f8091a2b3c4d5e6f7\",\"seq\":1,\"account\":\"\(account)\",\"config_dir\":\"\(configDir)\","
        guard kind == "grant" else {
            return head + "\"granted_at_epoch\":1790416800,\"holders\":[\(holderJSON)]}"
        }
        return head + "\"reservation_bp\":{\"five_hour\":1200,\"seven_day\":300},\"admitted_as\":\"known\","
            + "\"basis\":\"sticky\",\"observed\":\"none\",\"granted_at_epoch\":1790416800,\"holders\":[\(holderJSON)]}"
    }

    /// 실행 임대 표의 기록 파일 하나. 파일 이름은 `<id>.json` 이다. `modified` 를 주면 그 수정 시각으로 둔다.
    @discardableResult
    func writeRunnerLease(id: String, account: String = "work", configDir: String,
                          holders: [(pid: Int, start: Int64)], via: String = "run", label: String? = nil,
                          modified: Date? = nil) throws -> URL {
        try writeRunnerFile(id + ".json",
                            Self.runnerLeaseRecord(id: id, account: account, configDir: configDir, holders: holders,
                                                   via: via, label: label) + "\n",
                            modified: modified)
    }

    /// 실행 임대 표 디렉터리에 그대로의 바이트를 쓴다. 깨진 기록과 이름이 다른 파일을 놓기 위한 것이다.
    @discardableResult
    func writeRunnerFile(_ name: String, _ text: String, modified: Date? = nil) throws -> URL {
        let leases = environment.runnerLeasesDirectory
        try FileManager.default.createDirectory(at: leases, withIntermediateDirectories: true)
        let file = leases.appendingPathComponent(name)
        try Data(text.utf8).write(to: file)
        if let modified {
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
        }
        return file
    }

    /// 실행 임대 기록 생성기가 내는 필드 집합과 순서(한 줄 JSON). `label` 은 줄 때만 싣는다.
    static func runnerLeaseRecord(id: String, account: String = "work", configDir: String,
                                  holders: [(pid: Int, start: Int64)], via: String = "run",
                                  label: String? = nil) -> String {
        let holderJSON = holders.map { "{\"pid\":\($0.pid),\"start_epoch\":\($0.start)}" }.joined(separator: ",")
        let tail = label.map { ",\"label\":\"\($0)\"" } ?? ""
        return "{\"schema\":\"cc-lane-run-lease v1\",\"id\":\"\(id)\",\"account\":\"\(account)\","
            + "\"config_dir\":\"\(configDir)\",\"holders\":[\(holderJSON)],\"acquired_at_epoch\":1790416800,"
            + "\"via\":\"\(via)\"\(tail)}"
    }

    /// 계정 하나를 JSON 조각으로. 불변식 픽스처를 손으로 쓰기 위한 것이다. `lending` 은
    /// `interactive_lending` 값의 JSON 조각 그대로다(`"\"auto\""`, `"true"`, `"null"`). 주지 않으면 키가 없다.
    /// `publishOnly` 도 `publish_only` 값의 JSON 조각 그대로이고(`"true"`, `"\"yes\""`), 주면 그 뒤 키로 붙는다.
    /// `fiveHourLimit` 도 `five_hour_limit` 값의 JSON 조각 그대로이고(`"\"unlimited\""`, `"1"`), 주면 맨 끝 키로
    /// 붙는다.
    static func account(_ id: String, _ configDir: String, reserved: Bool = false,
                        unattended: String = "disabled", lending: String? = nil,
                        publishOnly: String? = nil, fiveHourLimit: String? = nil) -> String {
        let tail = (lending.map { ", \"interactive_lending\": \($0)" } ?? "")
            + (publishOnly.map { ", \"publish_only\": \($0)" } ?? "")
            + (fiveHourLimit.map { ", \"five_hour_limit\": \($0)" } ?? "")
        return """
            {"id": "\(id)", "config_dir": "\(configDir)", "label": "\(id)", \
            "interactive_reserved": \(reserved), "unattended": "\(unattended)", "added_at": "2026-09-26T10:00:00Z"\(tail)}
            """
    }

    static func document(_ accounts: [String]) -> String {
        "{\"schema\": \"cc-lane-accounts v1\", \"accounts\": [\(accounts.joined(separator: ", "))]}\n"
    }
}
