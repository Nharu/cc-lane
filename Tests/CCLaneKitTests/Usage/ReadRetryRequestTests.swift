import Foundation
import Testing
@testable import CCLaneKit

/// 다시 읽기 요청 파일. 쓰고 읽기, 다른 계정과 합치기, 유효 기간, 권한, 쓰레기 판독.
@Suite(.offPool) struct ReadRetryRequestTests {
    private let trash = FixtureTrash()
    private static let now = Date(timeIntervalSince1970: 1_900_000_000)
    private static let nowMs: Int64 = 1_900_000_000_000
    private static let day: Int64 = 86_400_000

    /// 아직 만들지 않은 사용량 디렉터리.
    private func directory() -> URL {
        trash.track(testTemporaryRoot
            .appendingPathComponent("cc-lane-read-retry-\(UUID().uuidString)", isDirectory: true))
    }

    private func plant(_ text: String, in directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: ReadRetryRequest.file(directory: directory))
    }

    private func text(in directory: URL) throws -> String {
        String(decoding: try Data(contentsOf: ReadRetryRequest.file(directory: directory)), as: UTF8.self)
    }

    private func document(_ accounts: String, schema: String = "cc-lane-read-retry v1") -> String {
        #"{"accounts":{\#(accounts)},"schema":"\#(schema)"}"#
    }

    private func live(_ directory: URL) -> [String: Int64] {
        ReadRetryRequest.live(directory: directory, now: Self.now)
    }

    /// 요청은 디렉터리를 만들고 누른 시각을 밀리초로 쓴다. 그 값이 그대로 읽힌다.
    @Test func requestIsReadBack() throws {
        let directory = directory()
        try ReadRetryRequest.request(account: "a", at: Self.now.addingTimeInterval(-0.5), directory: directory)
        #expect(try text(in: directory) == document(#""a":1899999999500"#))
        #expect(live(directory) == ["a": Self.nowMs - 500])
    }

    @Test func requestsOfDifferentAccountsAreMerged() throws {
        let directory = directory()
        try ReadRetryRequest.request(account: "a", at: Self.now.addingTimeInterval(-20), directory: directory)
        try ReadRetryRequest.request(account: "b", at: Self.now.addingTimeInterval(-10), directory: directory)
        #expect(live(directory) == ["a": Self.nowMs - 20_000, "b": Self.nowMs - 10_000])
        try ReadRetryRequest.request(account: "a", at: Self.now, directory: directory)
        #expect(live(directory) == ["a": Self.nowMs, "b": Self.nowMs - 10_000])
    }

    @Test func writingDropsRequestsOlderThanADay() throws {
        let directory = directory()
        try plant(document(#""old":\#(Self.nowMs - Self.day),"kept":\#(Self.nowMs - Self.day + 1)"#), in: directory)
        try ReadRetryRequest.request(account: "a", at: Self.now, directory: directory)
        #expect(try text(in: directory)
                == document(#""a":\#(Self.nowMs),"kept":\#(Self.nowMs - Self.day + 1)"#))
    }

    @Test func requestFileIsOwnerReadWriteOnlyAndAlone() throws {
        let directory = directory()
        try ReadRetryRequest.request(account: "a", at: Self.now, directory: directory)
        let path = ReadRetryRequest.file(directory: directory).path
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["read-retry-request"])
    }

    /// 미래의 요청과 하루가 지난 요청은 그 항목만 버린다. 지금과 같은 시각은 살아 있고 정확히 하루는 지난 것이다.
    @Test func onlyRequestsWithinTheLastDayAreLive() throws {
        let directory = directory()
        try plant(document("""
        "future":\(Self.nowMs + 1),"now":\(Self.nowMs),"recent":\(Self.nowMs - Self.day + 1),\
        "day":\(Self.nowMs - Self.day),"old":\(Self.nowMs - Self.day - 1)
        """), in: directory)
        #expect(live(directory) == ["now": Self.nowMs, "recent": Self.nowMs - Self.day + 1])
    }

    @Test func missingFileHasNoRequests() {
        #expect(live(directory()).isEmpty)
    }

    /// 읽을 수 없는 파일에는 요청이 없고, 다음 요청이 그 자리를 새로 쓴다.
    @Test(arguments: [
        "",
        "not json",
        "[]",
        #"{"accounts":{"a":1900000000000}}"#,
        #"{"accounts":{"a":1900000000000},"schema":"cc-lane-read-retry v2"}"#,
        #"{"accounts":{"a":"1900000000000"},"schema":"cc-lane-read-retry v1"}"#,
        #"{"accounts":{"a":1900000000000},"schema":"cc-lane-read-retry v1"}"# + String(repeating: " ", count: 64 * 1024),
    ])
    func unreadableFileHasNoRequestsAndIsReplaced(_ text: String) throws {
        let directory = directory()
        try plant(text, in: directory)
        #expect(live(directory).isEmpty)
        try ReadRetryRequest.request(account: "b", at: Self.now, directory: directory)
        #expect(live(directory) == ["b": Self.nowMs])
    }
}
