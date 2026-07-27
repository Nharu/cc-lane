import Testing
import Foundation
import Darwin
import CCLaneKit

/// PR 리뷰가 지적한 개별 하드닝 항목들의 회귀 게이트.
@Suite struct HardeningTests {
    private func tmpDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cc-lane-hard-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - LaneID 닫힌 도메인

    @Test func laneIDRejectsUnknownRawValue() {
        #expect(LaneID(rawValue: "cc") == .cc)
        #expect(LaneID(rawValue: "cci") == .cci)
        #expect(LaneID(rawValue: "ccx") == nil)
        #expect(LaneID(rawValue: "") == nil)
        #expect(LaneID.all == [.cc, .cci])
    }

    // MARK: - BoundedRing 클램프 + 디코드 불변식 복원

    @Test func boundedRingClampsNonPositiveCapacity() {
        var ring = BoundedRing<Int>(capacity: 0)
        #expect(ring.capacity == 1)
        ring.append(1); ring.append(2)
        #expect(ring.elements == [2])

        #expect(BoundedRing<Int>(capacity: -5).capacity == 1)
    }

    /// 손상된 durable이 디코드돼도 트랩하지 않고 불변식을 복원한다.
    @Test func boundedRingDecodeRestoresInvariant() throws {
        // capacity가 음수이고 elements가 그보다 긴, 디스크에서 올 수 있는 형상
        let corrupt = #"{"capacity":-3,"elements":[1,2,3,4,5]}"#
        let ring = try JSONDecoder().decode(BoundedRing<Int>.self, from: Data(corrupt.utf8))
        #expect(ring.capacity == 1)
        #expect(ring.elements.count <= ring.capacity)
        #expect(ring.elements == [5])   // 최신 것을 남긴다

        // capacity보다 긴 elements도 잘라 복원한다
        let overfull = #"{"capacity":2,"elements":[1,2,3,4]}"#
        let trimmed = try JSONDecoder().decode(BoundedRing<Int>.self, from: Data(overfull.utf8))
        #expect(trimmed.capacity == 2)
        #expect(trimmed.elements == [3, 4])
    }

    @Test func boundedRingRoundTripsNormalCase() throws {
        var ring = BoundedRing<Int>(capacity: 3)
        for i in 1...5 { ring.append(i) }
        let data = try JSONEncoder().encode(ring)
        let decoded = try JSONDecoder().decode(BoundedRing<Int>.self, from: data)
        #expect(decoded.capacity == 3)
        #expect(decoded.elements == [3, 4, 5])
    }

    // MARK: - StoreError 스키마 불일치

    @Test func schemaMismatchHasOwnCode() {
        #expect(StoreError.schemaMismatch(found: 2, expected: 1).code == "SCHEMA_MISMATCH")
        // 기존 코드를 재사용하지 않는다 — found/expected를 살린 의미가 뭉개진다.
        #expect(StoreError.schemaMismatch(found: 2, expected: 1).code != "IO_FAILED")
        #expect(StoreError.schemaMismatch(found: 2, expected: 1).code != "JSON_PARSE_FAILED")
    }

    // MARK: - LaneLock.probe가 자기 락을 풀지 않는다

    /// 보유 중인 인스턴스에서 probe()를 불러도 진짜 락이 유지된다.
    /// 결함 형상에서는 probe가 self.fd를 재사용해 같은 OFD 재취득(no-op) 후 LOCK_UN으로
    /// 자기 락을 조용히 해제했다.
    @Test func probeDoesNotReleaseHeldLock() throws {
        let vault = try tmpDir()
        let lock = try LaneLock(vaultDirectory: vault)
        try lock.acquireExclusive()

        #expect(lock.probe() == .heldByOther)   // 자기 자신도 다른 description에서 보면 점유 상태

        // probe 뒤에도 외부 프로세스는 여전히 락을 못 가져가야 한다.
        let script = try FlockHelper.materialize()
        let lockPath = vault.appendingPathComponent("cc-lane.lock").path
        #expect(try FlockHelper.probe(scriptURL: script, lockPath: lockPath) == "BUSY")

        try lock.release()
        #expect(try FlockHelper.probe(scriptURL: script, lockPath: lockPath) == "ACQUIRED")
    }

    // MARK: - 감사 append 유실의 관측 가능성

    @Test func droppedAppendsAreObservable() throws {
        let unwritable = FileManager.default.temporaryDirectory
            .appendingPathComponent("cc-lane-missing-\(UUID().uuidString)")
            .appendingPathComponent("log.jsonl")
        let log = AuditLog(path: unwritable)
        #expect(log.droppedAppends == 0)
        log.append(AuditEvent(event: "x", actor: .cli, fields: [:]))
        log.append(AuditEvent(event: "y", actor: .cli, fields: [:]))
        // append는 계약상 throw하지 않지만, 유실은 흔적 없이 사라지지 않는다.
        #expect(log.droppedAppends == 2)
    }

    // MARK: - 회전이 임계 미만에서는 일어나지 않는다

    @Test func rotationSkipsBelowThreshold() throws {
        let dir = try tmpDir()
        let path = dir.appendingPathComponent("cc-lane.log.jsonl")
        let log = AuditLog(path: path, rotateAtBytes: 1 << 20)
        log.append(AuditEvent(event: "small", actor: .cli, fields: [:]))
        log.rotateIfNeeded()
        #expect(!FileManager.default.fileExists(atPath: path.appendingPathExtension("1").path))
    }

    /// 회전이 반복돼도 계속 동작한다 — 락 fd를 프로세스 수명 동안 살려두면 두 번째 회전부터
    /// 자기 자신과 충돌해 영구 skip되고 로그가 무한히 자란다.
    @Test func repeatedRotationsKeepWorking() throws {
        let dir = try tmpDir()
        let path = dir.appendingPathComponent("cc-lane.log.jsonl")
        let log = AuditLog(path: path, rotateAtBytes: 50, keptGenerations: 3)

        for round in 0..<3 {
            for i in 0..<20 { log.append(AuditEvent(event: "r\(round)-\(i)", actor: .cli, fields: [:])) }
            log.rotateIfNeeded()
            let size = (try? Data(contentsOf: path))?.count ?? 0
            #expect(size == 0, "회전 \(round)회차가 수행되지 않았다")
        }
        #expect(FileManager.default.fileExists(atPath: path.appendingPathExtension("1").path))
        #expect(FileManager.default.fileExists(atPath: path.appendingPathExtension("2").path))
    }
}
