import Testing
import Foundation
import CryptoKit
@testable import CCLaneKit

// MARK: - 골든 사례의 형

/// 골든의 숫자 필드 하나. `bits` 는 토큰을 binary64 로 따로 읽은 비트이고, `token` 은 실패 메시지에만 쓴다.
enum GoldenField: Sendable {
    case number(bits: UInt64, token: String)
    /// JSON `null` 이거나 키가 없다.
    case null
    /// 숫자가 아닌 JSON 값(문자열·불리언 등).
    case nonNumber

    var bits: UInt64? {
        if case .number(let bits, _) = self { return bits }
        return nil
    }

    var label: String {
        switch self {
        case .number(_, let token): return token
        case .null: return "null"
        case .nonNumber: return "숫자 아님"
        }
    }
}

/// 골든 행의 조직 값. 비어 있지 않은 문자열만 해시된다.
enum GoldenOrg: Sendable {
    case string(String)
    case notHashed(String)

    var expectedHash: OrgHash? {
        if case .string(let value) = self { return OrgHash(organizationUUID: value) }
        return nil
    }
}

struct GoldenRow: Sendable {
    let org: GoldenOrg
    let weekly: GoldenField
    let session: GoldenField
    let weeklyReset: GoldenField
    let sessionReset: GoldenField
    let lastUpdated: GoldenField
}

/// 발행된 창 하나의 기대 비트. 리셋이 없으면 `resetsAt` 이 `nil` 이다.
enum GoldenWindow: Sendable {
    case window(utilization: UInt64, resetsAt: UInt64?, observedAt: UInt64)
    case windowNull
}

/// fleet 사다리의 좌석이 조인한 행(1부터). 발행기와의 차이를 기록할 뿐 비교 대상이 아니다.
enum GoldenSeat: Sendable {
    case fleet(Int)
    case fleetNone
}

/// 조직 하나로 로그인한 계정의 발행 기대값. `row` 는 발행기가 조인할 행(1부터)이다.
struct GoldenAccount: Sendable {
    let org: String
    let row: Int
    let seat: GoldenSeat?
    let fiveHour: GoldenWindow
    let sevenDay: GoldenWindow
    let exhaustedUntil: UInt64?
}

enum GoldenPayload: Sendable {
    case text(String)
    case bytes([UInt8])

    var data: Data {
        switch self {
        case .text(let text): return Data(text.utf8)
        case .bytes(let bytes): return Data(bytes)
        }
    }
}

/// `profiles_v3` 자리에 데이터·문자열이 아닌 plist 값.
enum GoldenPlistValue: Sendable {
    case integer(Int)
    case dictionary([String: String])
    case array([String])
    case bool(Bool)
    case real(Double)
    case date(Double)

    var value: Any {
        switch self {
        case .integer(let value): return value
        case .dictionary(let value): return value
        case .array(let value): return value
        case .bool(let value): return value
        case .real(let value): return value
        case .date(let epoch): return Date(timeIntervalSince1970: epoch)
        }
    }
}

/// 페이로드를 plist 에 싣는 방식.
enum GoldenContainer: Sendable {
    case data
    case base64String
    /// 76 열마다 줄을 바꾸고 마지막 줄도 줄바꿈으로 끝나는 base64.
    case base64StringWrapped76
    /// 페이로드 텍스트를 문자열 값 그대로.
    case string
    case plistValue(GoldenPlistValue)
    /// plist 가 아닌 원시 파일 바이트.
    case rawFile([UInt8])
    case keyAbsent
    case noFile
    /// 패딩 길이를 맞춰 plist 파일 크기를 정확히 `fileSize` 로 만든다.
    case sized(fileSize: Int, prefix: String, suffix: String)
}

enum GoldenFormat: Sendable {
    case binary
    case xml
}

enum GoldenExpectation: Sendable {
    /// fleet 와 발행기가 모두 `ok` 다. 행은 plist 순서의 살아 있는 행이다.
    case ok(rows: [GoldenRow], accounts: [GoldenAccount])
    case parseError
    case unavailable
    /// fleet 는 `ok` 로 읽지만 발행기는 읽지 못하는 입력. 발행기는 `parse-error` 다.
    case boundary(fleetRows: Int)
}

struct FleetGoldenCase: Sendable {
    let name: String
    let payload: GoldenPayload?
    let payloadSHA256: String?
    let container: GoldenContainer
    let format: GoldenFormat
    /// 파일 권한을 0 으로 둔다.
    let unreadable: Bool
    /// plist 의 mtime(유닉스 초, 소수 가능). 파일이 없으면 `nil`.
    let modifiedAt: Double?
    let nowSeconds: Int64
    let expectation: GoldenExpectation
}

// MARK: - 시험

/// 고치지 않은 fleet 트래커 판독의 골든 위에서 발행기의 판독과 발행값을 비교한다.
///
/// 직접 층은 `TrackerIngest.read(nowSeconds:)` 의 상태·살아 있는 행·원시 필드 비트를 골든과 비교하고, 파생층은
/// 조직마다 로그인한 계정으로 발행한 창을 따로 유도한 비트와 비교한다. 숫자 기대값은 Swift 로 골든 토큰을 읽지
/// 않는다 — 같은 함수끼리 비교하면 아무것도 확인하지 않기 때문이다.
///
/// 사례마다 동기 파일 I/O 를 하므로 스위트 안의 순서만 직렬화한다. 사례 수백 개가 한꺼번에 돌면 협력 스레드를
/// 모두 붙잡아 시간 예산을 재는 다른 스위트의 태스크가 늦게 깨어난다. 다른 스위트와의 동시 실행은 막지 않으므로,
/// 작업자가 하나뿐인 풀에서는 동기 사례가 도는 동안 그 작업자를 이 스위트가 쥔다.
@Suite(.serialized) struct FleetParityTests {
    private let trash = FixtureTrash()

    private static let cases = FleetGoldenCase.all

    @Test func caseTableHoldsEveryGoldenRun() {
        #expect(Self.cases.count == 95)
        #expect(Set(Self.cases.map(\.name)).count == Self.cases.count)
    }

    @Test func payloadLiteralsMatchTheGeneratorBytes() throws {
        for (index, golden) in Self.cases.enumerated() {
            guard let expected = golden.payloadSHA256 else { continue }
            let payload = try #require(golden.payload, "\(index + 1) \(golden.name)")
            let digest = SHA256.hash(data: payload.data).map { String(format: "%02x", $0) }.joined()
            #expect(digest == expected, "\(index + 1) \(golden.name)")
        }
    }

    @Test(arguments: Array(FleetGoldenCase.all.indices))
    func trackerReadingMatchesTheGolden(_ index: Int) throws {
        let golden = Self.cases[index]
        let tag = "\(index + 1) \(golden.name)"
        let fixture = try UsageFixture(trash: trash)
        try write(golden, into: fixture, tag: tag)
        if golden.unreadable { try setPermissions(0, fixture) }
        defer { if golden.unreadable { try? setPermissions(0o600, fixture) } }

        let reading = TrackerIngest(plist: fixture.trackerPlist).read(nowSeconds: golden.nowSeconds)
        switch golden.expectation {
        case .parseError, .boundary:
            #expect(reading == .parseError, "\(tag)")
        case .unavailable:
            #expect(reading == .unavailable, "\(tag)")
        case .ok(let rows, _):
            #expect(reading.status == .ok, "\(tag)")
            #expect(reading.rows.count == rows.count, "\(tag): 행 수")
            for (number, (actual, expected)) in zip(reading.rows, rows).enumerated() {
                let at = "\(tag) 행 \(number + 1)"
                #expect(actual.orgHash == expected.org.expectedHash, "\(at) 조직")
                expectBits(actual.weeklyPercentRaw, expected.weekly, "\(at) 주간 퍼센트")
                expectBits(actual.sessionPercentRaw, expected.session, "\(at) 세션 퍼센트")
                expectBits(actual.weeklyResetCocoa, expected.weeklyReset, "\(at) 주간 리셋")
                expectBits(actual.sessionResetCocoa, expected.sessionReset, "\(at) 세션 리셋")
                expectBits(actual.lastUpdatedCocoa, expected.lastUpdated, "\(at) 갱신 시각")
            }
        }
    }

    @Test(arguments: Array(FleetGoldenCase.all.indices))
    func publishedWindowsMatchTheDerivedBits(_ index: Int) throws {
        let golden = Self.cases[index]
        guard case .ok(let rows, let accounts) = golden.expectation else { return }
        let tag = "\(index + 1) \(golden.name)"
        try expectJoinRows(accounts, rows: rows, tag: tag)

        let fixture = try UsageFixture(trash: trash)
        try write(golden, into: fixture, tag: tag)
        var inventory: [(id: String, configDir: String)] = []
        for (number, account) in accounts.enumerated() {
            let id = "acct\(number + 1)"
            inventory.append((id, try fixture.account(id, org: account.org)))
        }
        try fixture.writeInventory(inventory)
        let report = try fixture.publisher().publishOnce(
            now: Date(timeIntervalSince1970: Double(golden.nowSeconds)))
        #expect(report.trackerStatus == "ok", "\(tag)")
        #expect(report.accountCount == accounts.count, "\(tag)")
        let observed = accounts.filter { !($0.fiveHour.isNull && $0.sevenDay.isNull) }.count
        #expect(report.observedAccountCount == observed, "\(tag): 관측 수")

        let published = try publishedAccounts(fixture, tag: tag)
        #expect(published.count == accounts.count, "\(tag): 계정 수")
        for (number, (object, expected)) in zip(published, accounts).enumerated() {
            let at = "\(tag) 계정 \(number + 1)"
            guard case .present(.object(let windows)) = object.get("windows") else {
                Issue.record("\(at): windows 가 객체가 아니다"); continue
            }
            expectWindow(windows.get("five_hour"), expected.fiveHour, "\(at) five_hour")
            expectWindow(windows.get("seven_day"), expected.sevenDay, "\(at) seven_day")
            expectNumber(object.get("exhausted_until_epoch"), expected.exhaustedUntil, "\(at) 소진 시각")
        }
    }

    /// 발행 시각은 초로 내린다. 같은 입력을 반 초 늦게 발행해도 바이트가 같다.
    @Test func publishFloorsTheClockToWholeSeconds() throws {
        let golden = FleetGoldenCase.case08
        guard case .ok(_, let accounts) = golden.expectation else {
            Issue.record("사례가 ok 가 아니다"); return
        }
        let fixture = try UsageFixture(trash: trash)
        try write(golden, into: fixture, tag: golden.name)
        var inventory: [(id: String, configDir: String)] = []
        for (number, account) in accounts.enumerated() {
            let id = "acct\(number + 1)"
            inventory.append((id, try fixture.account(id, org: account.org)))
        }
        try fixture.writeInventory(inventory)
        let whole = Date(timeIntervalSince1970: Double(golden.nowSeconds))
        let first = try fixture.publisher().publishOnce(now: whole)
        let wholeBytes = try fixture.usageBytes()
        let second = try fixture.publisher().publishOnce(now: whole.addingTimeInterval(0.5))
        #expect(second == first)
        #expect(try fixture.usageBytes() == wholeBytes)
        #expect(first.observedAccountCount == accounts.count)
        let text = String(decoding: try #require(try fixture.usageBytes()), as: UTF8.self)
        #expect(text.contains("\"written_at_epoch\": \(golden.nowSeconds),"))
    }

    // MARK: - 픽스처

    private func write(_ golden: FleetGoldenCase, into fixture: UsageFixture, tag: String) throws {
        let format: PropertyListSerialization.PropertyListFormat = golden.format == .xml ? .xml : .binary
        let modifiedAt = golden.modifiedAt ?? 0
        let payload = golden.payload?.data
        switch golden.container {
        case .noFile:
            return
        case .data:
            try fixture.writeTrackerValue(try #require(payload, "\(tag)"), format: format, modifiedAt: modifiedAt)
        case .base64String:
            let text = try #require(payload, "\(tag)").base64EncodedString()
            try fixture.writeTrackerValue(text, format: format, modifiedAt: modifiedAt)
        case .base64StringWrapped76:
            let flat = try #require(payload, "\(tag)").base64EncodedString()
            var wrapped = ""
            var rest = Substring(flat)
            while !rest.isEmpty {
                wrapped += String(rest.prefix(76)) + "\n"
                rest = rest.dropFirst(76)
            }
            try fixture.writeTrackerValue(wrapped, format: format, modifiedAt: modifiedAt)
        case .string:
            let text = String(decoding: try #require(payload, "\(tag)"), as: UTF8.self)
            try fixture.writeTrackerValue(text, format: format, modifiedAt: modifiedAt)
        case .plistValue(let value):
            try fixture.writeTrackerValue(value.value, format: format, modifiedAt: modifiedAt)
        case .rawFile(let bytes):
            try fixture.writeTrackerFile(Data(bytes), modifiedAt: modifiedAt)
        case .keyAbsent:
            try fixture.writeTrackerValue(nil, format: format, modifiedAt: modifiedAt)
        case .sized(let fileSize, let prefix, let suffix):
            try writeSized(fileSize, prefix: prefix, suffix: suffix, into: fixture, modifiedAt: modifiedAt)
            let size = try FileManager.default.attributesOfItem(atPath: fixture.trackerPlist.path)[.size] as? Int
            #expect(size == fileSize, "\(tag): plist 크기")
        }
    }

    /// 패딩 길이를 고쳐 가며 plist 파일 크기를 목표에 맞춘다.
    private func writeSized(_ target: Int, prefix: String, suffix: String, into fixture: UsageFixture,
                            modifiedAt: Double) throws {
        var padding = 1000
        for _ in 0..<8 {
            let payload = Data((prefix + String(repeating: "x", count: padding) + suffix).utf8)
            try fixture.writeTrackerValue(payload, format: .binary, modifiedAt: modifiedAt)
            let size = try #require(
                try FileManager.default.attributesOfItem(atPath: fixture.trackerPlist.path)[.size] as? Int)
            if size == target { return }
            padding += target - size
        }
    }

    private func setPermissions(_ mode: Int, _ fixture: UsageFixture) throws {
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: fixture.trackerPlist.path)
    }

    // MARK: - 비교

    private func expectBits(_ actual: Double?, _ expected: GoldenField, _ at: String) {
        #expect(actual?.bitPattern == expected.bits,
                "\(at): 기대 \(expected.label), 실제 \(actual.map { String($0) } ?? "nil")")
    }

    /// 조인 행은 같은 조직의 처음 살아 있는 행이고, 좌석 기록이 있으면 그 행도 같은 조직이다.
    private func expectJoinRows(_ accounts: [GoldenAccount], rows: [GoldenRow], tag: String) throws {
        for account in accounts {
            let same = rows.indices.filter {
                if case .string(let org) = rows[$0].org { return org == account.org }
                return false
            }
            #expect(same.first.map { $0 + 1 } == account.row, "\(tag): 조인 행")
            if case .fleet(let seat)? = account.seat {
                #expect(same.contains(seat - 1), "\(tag): 좌석 행")
            }
        }
    }

    private func publishedAccounts(_ fixture: UsageFixture, tag: String) throws -> [JSONObject] {
        guard case .object(let envelope) = try CanonJSON.parse(try #require(try fixture.usageBytes())),
              case .present(.array(let accounts)) = envelope.get("accounts")
        else { Issue.record("\(tag): 봉투 모양이 다르다"); return [] }
        return accounts.compactMap {
            if case .object(let object) = $0 { return object }
            return nil
        }
    }

    private func expectWindow(_ slot: Slot, _ expected: GoldenWindow, _ at: String) {
        switch (slot, expected) {
        case (.present(.null), .windowNull):
            return
        case (.present(.object(let window)), .window(let utilization, let resetsAt, let observedAt)):
            expectNumber(window.get("utilization"), utilization, "\(at) utilization")
            expectNumber(window.get("resets_at_epoch"), resetsAt, "\(at) resets_at_epoch")
            expectNumber(window.get("observed_at_epoch"), observedAt, "\(at) observed_at_epoch")
            guard case .present(.string(let source)) = window.get("source") else {
                Issue.record("\(at): source 가 문자열이 아니다"); return
            }
            #expect(source.value == "tracker", "\(at) source")
        default:
            Issue.record("\(at): 기대 \(expected), 실제 \(slot)")
        }
    }

    /// 발행된 숫자 하나. 기대가 `nil` 이면 JSON `null` 이어야 한다.
    private func expectNumber(_ slot: Slot, _ expected: UInt64?, _ at: String) {
        switch slot {
        case .present(.null):
            #expect(expected == nil, "\(at): null 이 아니어야 한다")
        case .present(.number(let number)):
            #expect(number.doubleValue?.bitPattern == expected,
                    "\(at): 기대 \(expected.map { String(Double(bitPattern: $0)) } ?? "null")")
        default:
            Issue.record("\(at): 숫자도 null 도 아니다")
        }
    }
}

private extension GoldenWindow {
    var isNull: Bool {
        if case .windowNull = self { return true }
        return false
    }
}
