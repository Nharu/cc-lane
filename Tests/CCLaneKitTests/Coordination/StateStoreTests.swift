import Testing
import Foundation
import CCLaneKit

private struct Durable: Codable, Sendable, Equatable { var latch: Int; var breadcrumb: String }
private struct Derived: Codable, Sendable, Equatable { var health: String }

@Suite struct StateStoreTests {
    private let trash = FixtureTrash()

    private func tmpPath() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cc-lane-state-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        trash.track(dir)
        return dir.appendingPathComponent("state.json")
    }

    @Test func writeThenLoadDurableRoundTrips() throws {
        let store = StateStore<Durable, Derived>(path: try tmpPath(), schema: 1)
        try store.write(durable: Durable(latch: 3, breadcrumb: "crumb"), derived: Derived(health: "green"))
        #expect(try store.loadDurable() == Durable(latch: 3, breadcrumb: "crumb"))
    }

    @Test func loadDurableAbsentReturnsNil() throws {
        let store = StateStore<Durable, Derived>(path: try tmpPath(), schema: 1)
        #expect(try store.loadDurable() == nil)
    }

    @Test func schemaMismatchThrows() throws {
        let path = try tmpPath()
        try StateStore<Durable, Derived>(path: path, schema: 1)
            .write(durable: Durable(latch: 1, breadcrumb: "x"), derived: Derived(health: "green"))
        let newer = StateStore<Durable, Derived>(path: path, schema: 2)
        #expect(throws: StoreError.self) { try newer.loadDurable() }
    }

    /// **옛 스키마 파일을 읽으면 스키마 불일치가 나오고 JSON 파스 실패는 나오지 않는다.**
    ///
    /// 봉투 전체를 먼저 디코드하는 구현에서는 옛 `durable` 형상이 스키마 비교보다 **먼저** 실패해
    /// `decodeFailed`가 나오고 `schemaMismatch`에는 도달하지 못한다. 그러면 "판본이 다르다"가
    /// "파일이 깨졌다"로 보고되어 조치 축이 완전히 어긋난다.
    @Test func oldSchemaFileYieldsSchemaMismatchNotParseFailure() throws {
        let path = try tmpPath()
        // 옛 판본 + 현재 `Durable`로는 디코드되지 않는 옛 durable 형상.
        let legacy = #"{"schema":1,"durable":{"legacyLatch":"three"},"derived":{"health":"green"}}"#
        try Data(legacy.utf8).write(to: path)
        let store = StateStore<Durable, Derived>(path: path, schema: StateSchema.current.rawValue)

        do {
            _ = try store.loadDurable()
            Issue.record("옛 스키마 파일을 읽고도 throw하지 않았다")
        } catch let error as StoreError {
            #expect(error == .schemaMismatch(found: 1, expected: 2))
            #expect(error.code == "SCHEMA_MISMATCH")
            #expect(error.code != "JSON_PARSE_FAILED")
        }
    }

    /// 스냅샷 진입점도 같은 순서를 쓴다 — 한쪽만 고치면 두 진입점이 같은 파일에 다른 원인을 보고한다.
    @Test func readSnapshotUsesSameTwoStageDecode() throws {
        let path = try tmpPath()
        let legacy = #"{"schema":1,"durable":{"legacyLatch":"three"},"derived":{"health":"green"}}"#
        try Data(legacy.utf8).write(to: path)
        let store = StateStore<Durable, Derived>(path: path, schema: StateSchema.current.rawValue)

        do {
            _ = try store.readSnapshot()
            Issue.record("옛 스키마 파일을 읽고도 throw하지 않았다")
        } catch let error as StoreError {
            #expect(error == .schemaMismatch(found: 1, expected: 2))
        }
    }

    /// 스키마가 맞는데 형상이 깨진 파일은 여전히 파스 실패다 — 두 원인이 뒤바뀌지 않는다.
    @Test func matchingSchemaWithBrokenShapeIsStillParseFailure() throws {
        let path = try tmpPath()
        let broken = #"{"schema":2,"durable":{"latch":"not-a-number"},"derived":{"health":"green"}}"#
        try Data(broken.utf8).write(to: path)
        let store = StateStore<Durable, Derived>(path: path, schema: 2)

        do {
            _ = try store.loadDurable()
            Issue.record("형상이 깨진 파일을 읽고도 throw하지 않았다")
        } catch let error as StoreError {
            #expect(error.code == "JSON_PARSE_FAILED")
        }
    }

    /// 새로 쓰는 파일은 현재 판본을 단다.
    @Test func defaultSchemaIsCurrentEnvelopeVersion() throws {
        let path = try tmpPath()
        let store = StateStore<Durable, Derived>(path: path)
        try store.write(durable: Durable(latch: 1, breadcrumb: "x"), derived: Derived(health: "green"))
        let raw = String(decoding: try Data(contentsOf: path), as: UTF8.self)
        #expect(raw.contains("\"schema\":\(StateSchema.current.rawValue)"))
    }

    @Test func readSnapshotReturnsDurableAndDerived() throws {
        let store = StateStore<Durable, Derived>(path: try tmpPath(), schema: 1)
        try store.write(durable: Durable(latch: 9, breadcrumb: "b"), derived: Derived(health: "degraded"))
        let snapshot = try store.readSnapshot()
        #expect(snapshot?.durable == Durable(latch: 9, breadcrumb: "b"))
        #expect(snapshot?.derived == Derived(health: "degraded"))
    }
}
