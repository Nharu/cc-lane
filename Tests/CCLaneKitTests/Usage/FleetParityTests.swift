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

/// 조직 하나로 로그인한 계정의 발행 기대값. `row` 는 fleet 가 조인한 행(1부터)이다.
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
    /// fleet 가 `ok` 로 읽은 입력. 행은 plist 순서의 살아 있는 행이다.
    case ok(rows: [GoldenRow], accounts: [GoldenAccount])
    case parseError
    case unavailable
    /// fleet 는 `ok` 로 읽지만 옛 발행기 판독은 읽지 못하던 입력.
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

/// fleet 가 계정마다 유도한 창 값을 수집 상태 파일의 성공 관측으로 옮겨 발행하고, 발행된 창과 소진 시각을 골든
/// 비트와 비교한다.
///
/// 수집 상태의 시각은 정수 초이므로 골든 시각은 정수 초로 내려 싣고, 시각 기대값도 같은 내림을 거친 비트다.
/// 사용률은 골든 비트를 그대로 싣고 그대로 기대한다. 발행된 창의 출처는 `oauth-usage` 다.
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
    func publishedWindowsMatchTheDerivedBits(_ index: Int) throws {
        let golden = Self.cases[index]
        guard case .ok(_, let accounts) = golden.expectation else { return }
        let tag = "\(index + 1) \(golden.name)"

        let fixture = try UsageFixture(trash: trash)
        try writeInputs(accounts, into: fixture, tag: tag)
        let report = try fixture.publisher().publishOnce(
            now: Date(timeIntervalSince1970: Double(golden.nowSeconds)))
        #expect(report.accountCount == accounts.count, "\(tag)")
        let observed = accounts.filter { !($0.fiveHour.isNull && $0.sevenDay.isNull) }.count
        #expect(report.observedAccountCount == observed, "\(tag): 관측 수")
        #expect(report.collectionOkCount == observed, "\(tag): 수집 성공 수")

        let published = try publishedAccounts(fixture, tag: tag)
        #expect(published.count == accounts.count, "\(tag): 계정 수")
        for (number, (object, expected)) in zip(published, accounts).enumerated() {
            let at = "\(tag) 계정 \(number + 1)"
            guard case .present(.object(let windows)) = object.get("windows") else {
                Issue.record("\(at): windows 가 객체가 아니다"); continue
            }
            expectWindow(windows.get("five_hour"), expected.fiveHour, "\(at) five_hour")
            expectWindow(windows.get("seven_day"), expected.sevenDay, "\(at) seven_day")
            expectNumber(object.get("exhausted_until_epoch"), expected.exhaustedUntil.map(Self.wholeSecondBits),
                         "\(at) 소진 시각")
        }
    }

    /// 발행 시각은 초로 내린다. 같은 입력을 반 초 늦게 발행해도 바이트가 같다.
    @Test func publishFloorsTheClockToWholeSeconds() throws {
        let golden = FleetGoldenCase.case08
        guard case .ok(_, let accounts) = golden.expectation else {
            Issue.record("사례가 ok 가 아니다"); return
        }
        let fixture = try UsageFixture(trash: trash)
        try writeInputs(accounts, into: fixture, tag: golden.name)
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

    /// 골든 시각 비트를 정수 초로 내린 값.
    private static func wholeSeconds(_ bits: UInt64) -> Int64 {
        Int64(Double(bitPattern: bits).rounded(.down))
    }

    /// 정수 초로 내린 골든 시각의 binary64 비트.
    private static func wholeSecondBits(_ bits: UInt64) -> UInt64 {
        Double(wholeSeconds(bits)).bitPattern
    }

    /// 계정마다 로그인한 계정 디렉터리·인벤토리와, 창이 하나라도 있는 계정의 성공 수집 항목을 쓴다. 두 창의 관측
    /// 시각은 한 관측이므로 같아야 한다.
    private func writeInputs(_ accounts: [GoldenAccount], into fixture: UsageFixture, tag: String) throws {
        var inventory: [(id: String, configDir: String)] = []
        var collected: [UsageFixture.Collected] = []
        for (number, account) in accounts.enumerated() {
            let id = "acct\(number + 1)"
            inventory.append((id, try fixture.account(id, org: account.org)))
            let observations = [account.fiveHour.observedAt, account.sevenDay.observedAt].compactMap { $0 }
            guard let observedAt = observations.first else { continue }
            #expect(Set(observations).count == 1, "\(tag) 계정 \(number + 1): 두 창의 관측 시각")
            let success = UsageCollectionSuccess(fiveHour: account.fiveHour.collected,
                                                 sevenDay: account.sevenDay.collected,
                                                 observedAtEpoch: Self.wholeSeconds(observedAt))
            collected.append(UsageFixture.Collected(id: id, configDir: nil, success: success,
                                                    attemptedAt: success.observedAtEpoch, reason: nil))
        }
        try fixture.writeInventory(inventory)
        try fixture.writeCollection(collected)
    }

    // MARK: - 비교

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
            expectNumber(window.get("resets_at_epoch"), resetsAt.map(Self.wholeSecondBits), "\(at) resets_at_epoch")
            expectNumber(window.get("observed_at_epoch"), Self.wholeSecondBits(observedAt), "\(at) observed_at_epoch")
            guard case .present(.string(let source)) = window.get("source") else {
                Issue.record("\(at): source 가 문자열이 아니다"); return
            }
            #expect(source.value == "oauth-usage", "\(at) source")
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

    var observedAt: UInt64? {
        if case .window(_, _, let observedAt) = self { return observedAt }
        return nil
    }

    /// 수집 상태에 싣는 창. 사용률은 골든 비트 그대로, 리셋은 정수 초로 내린다.
    var collected: UsageCollectionWindow? {
        guard case .window(let utilization, let resetsAt, _) = self else { return nil }
        return UsageCollectionWindow(utilization: Double(bitPattern: utilization),
                                     resetsAtEpoch: resetsAt.map { Int64(Double(bitPattern: $0).rounded(.down)) })
    }
}
