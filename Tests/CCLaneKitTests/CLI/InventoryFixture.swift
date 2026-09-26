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
    static let fingerprint = "Fri Sep  4 00:35:25 2026"

    init(trash: FixtureTrash) throws {
        let root = FileManager.default.temporaryDirectory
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
        AccountLifecycle(environment: environment, probe: probe, now: { Self.clock })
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

    func writeLease(lineage: String, configDir: String, pid: Int? = nil, fingerprint: String? = nil) throws {
        let leases = environment.leasesDirectory
        try FileManager.default.createDirectory(at: leases, withIntermediateDirectories: true)
        var fields = ["\"config_dir\": \"\(configDir)\""]
        if let pid { fields.append("\"owner_pid\": \(pid)") }
        if let fingerprint { fields.append("\"owner_fingerprint\": \"\(fingerprint)\"") }
        try Data("{\(fields.joined(separator: ", "))}\n".utf8)
            .write(to: leases.appendingPathComponent("\(lineage).json"))
    }

    /// 계정 하나를 JSON 조각으로. 불변식 픽스처를 손으로 쓰기 위한 것이다.
    static func account(_ id: String, _ configDir: String, reserved: Bool = false,
                        unattended: String = "disabled") -> String {
        """
        {"id": "\(id)", "config_dir": "\(configDir)", "label": "\(id)", \
        "interactive_reserved": \(reserved), "unattended": "\(unattended)", "added_at": "2026-09-26T10:00:00Z"}
        """
    }

    static func document(_ accounts: [String]) -> String {
        "{\"schema\": \"cc-lane-accounts v1\", \"accounts\": [\(accounts.joined(separator: ", "))]}\n"
    }
}
