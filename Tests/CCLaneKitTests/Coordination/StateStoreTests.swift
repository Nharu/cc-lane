import Testing
import Foundation
import CCLaneKit

private struct Durable: Codable, Sendable, Equatable { var latch: Int; var breadcrumb: String }
private struct Derived: Codable, Sendable, Equatable { var health: String }

@Suite struct StateStoreTests {
    private func tmpPath() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cc-lane-state-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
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
        #expect(throws: StateStore<Durable, Derived>.LoadError.self) { try newer.loadDurable() }
    }

    @Test func readSnapshotReturnsDurableAndDerived() throws {
        let store = StateStore<Durable, Derived>(path: try tmpPath(), schema: 1)
        try store.write(durable: Durable(latch: 9, breadcrumb: "b"), derived: Derived(health: "degraded"))
        let snapshot = try store.readSnapshot()
        #expect(snapshot?.durable == Durable(latch: 9, breadcrumb: "b"))
        #expect(snapshot?.derived == Derived(health: "degraded"))
    }
}
