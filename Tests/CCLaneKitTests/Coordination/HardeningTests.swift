import Testing
import Foundation
import Dispatch
import Darwin
import CCLaneKit

/// PR 리뷰가 지적한 개별 하드닝 항목들의 회귀 게이트.
@Suite struct HardeningTests {
    private let trash = FixtureTrash()

    private func tmpDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cc-lane-hard-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return trash.track(dir)
    }

    // MARK: - LaneID 닫힌 도메인

    @Test func laneIDRejectsUnknownRawValue() {
        #expect(LaneID(rawValue: "cc") == .cc)
        #expect(LaneID(rawValue: "cci") == .cci)
        #expect(LaneID(rawValue: "ccx") == nil)
        #expect(LaneID(rawValue: "") == nil)
        #expect(LaneID.all == [.cc, .cci])
    }

    /// 닫힌 도메인은 자기 인코딩을 소유한다 — 하류가 각자 인코딩을 발명하면 그 표현이 디스크에
    /// 남는 순간 사실상 되돌릴 수 없다. 미지 값은 조용히 통과하지 않고 손상으로 던진다.
    @Test func laneIDRoundTripsAndRejectsUnknownOnDecode() throws {
        let encoded = try JSONEncoder().encode([LaneID.cc, .cci])
        #expect(String(decoding: encoded, as: UTF8.self) == #"["cc","cci"]"#)
        #expect(try JSONDecoder().decode([LaneID].self, from: encoded) == [.cc, .cci])

        #expect(throws: DecodingError.self) {
            _ = try JSONDecoder().decode(LaneID.self, from: Data(#""ccx""#.utf8))
        }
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
        #expect(try lock.acquireExclusive(within: .seconds(2)) == .acquired)

        #expect(lock.probe() == .heldByOther)   // 자기 자신도 다른 description에서 보면 점유 상태

        // probe 뒤에도 외부 프로세스는 여전히 락을 못 가져가야 한다.
        let script = try FlockHelper.materialize(trash: trash)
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

    /// 유실 카운터는 seam 요구사항이다 — 프로토콜 뒤에 있는 conformer도 반드시 답한다.
    /// 기본 구현을 주면 유실을 세지 않는 conformer가 "유실 없음"을 검사 없이 주장하게 된다.
    @Test func droppedAppendsIsReachableThroughSeam() throws {
        let unwritable = FileManager.default.temporaryDirectory
            .appendingPathComponent("cc-lane-missing-\(UUID().uuidString)")
            .appendingPathComponent("log.jsonl")
        let seam: any AuditLogWriting = AuditLog(path: unwritable)
        seam.append(event: "x", actor: .unattended, fields: [:])
        #expect(seam.droppedAppends == 1)
    }

    // MARK: - 부분 write 되감기

    /// **단일 writer 되감기 산술.** 부분 write 뒤에 잘린 꼬리가 남지 않고 유실이 정확히 1 로
    /// 세어진다. 이 가지는 자원 압박에서만 실행되므로 `writeBytes` 이음매 없이는 어떤 테스트도
    /// 태우지 못한다 — 이음매를 도입한 이유가 그것이고, 이 단언이 그 이음매의 첫 소비자다.
    @Test func partialWriteRewindLeavesNoTruncatedTail() throws {
        let dir = try tmpDir()
        let path = dir.appendingPathComponent("cc-lane.log.jsonl")

        let seed = AuditLog(path: path)
        seed.append(AuditEvent(event: "seed", actor: .cli, fields: [:]))
        let sizeAfterSeed = try Data(contentsOf: path).count
        #expect(sizeAfterSeed > 0, "기준 레코드가 쓰이지 않아 이 테스트가 아무것도 재지 못한다")

        // 절반만 내보내고 그 짧은 반환값을 그대로 돌려주는 이음매 — 부분 write 그 자체다.
        let log = AuditLog(path: path, writeBytes: { fd, buf, count in
            Darwin.write(fd, buf, max(1, count / 2))
        })
        log.append(AuditEvent(event: "partialrecord", actor: .cli, fields: [:]))

        #expect(log.droppedAppends == 1)
        let text = try String(contentsOf: path, encoding: .utf8)
        #expect(!text.contains("partialrecord"), "잘린 꼬리가 남았다 — \(text)")
        #expect(try Data(contentsOf: path).count == sizeAfterSeed,
                "되감기가 우리 바이트를 정확히 걷어내지 않았다")
    }

    /// **되감기가 동시 추가자의 완주 레코드를 지우지 않는다.**
    ///
    /// 이음매가 우리 부분 write 와 `ftruncate` **사이**에 실제 추가자를 끼워 넣는다 — 리뷰가
    /// C 로 재현한 syscall 순서를 이 프로세스 안에서 그대로 만든 것이다. 배제가 없으면 그
    /// 추가자의 레코드는 `end` 보다 뒤에 놓여 `ftruncate(end - n)` 에 함께 잘려 나가고,
    /// 피해자의 `write` 는 성공을 반환했으므로 **어느 카운터에도 잡히지 않는다.**
    ///
    /// 이 단언의 초록은 벽시계에 의존하지 않는다 — 배제가 있으면 끼어든 추가자는 우리가
    /// 락을 놓은 뒤에 쓰므로 순서와 무관하게 살아남는다. 아래 `sleep` 은 배제를 지웠을 때
    /// **빨개지는 쪽**을 확실히 하기 위한 것이지 초록의 조건이 아니다.
    @Test func rewindDoesNotEraseConcurrentAppendersCompletedRecord() throws {
        let dir = try tmpDir()
        let path = dir.appendingPathComponent("cc-lane.log.jsonl")

        let seed = AuditLog(path: path)
        seed.append(AuditEvent(event: "seed", actor: .cli, fields: [:]))

        let other = AuditLog(path: path)
        let done = DispatchSemaphore(value: 0)

        let log = AuditLog(path: path, writeBytes: { fd, buf, count in
            let n = Darwin.write(fd, buf, max(1, count / 2))
            let thread = Thread {
                other.append(AuditEvent(event: "interloper", actor: .cli, fields: [:]))
                done.signal()
            }
            thread.start()
            Thread.sleep(forTimeInterval: 0.05)
            return n
        })
        log.append(AuditEvent(event: "partialrecord", actor: .cli, fields: [:]))

        #expect(done.wait(timeout: .now() + .seconds(10)) == .success,
                "끼어든 추가자가 상한 안에 끝나지 않았다")

        let text = try String(contentsOf: path, encoding: .utf8)
        #expect(text.contains("interloper"), "완주한 추가자의 레코드가 흔적 없이 사라졌다 — \(text)")
        #expect(text.contains("seed"), "우리보다 먼저 완주한 레코드가 사라졌다 — \(text)")
        #expect(!text.contains("partialrecord"), "잘린 꼬리가 남았다 — \(text)")
        #expect(log.droppedAppends == 1)
        #expect(other.droppedAppends == 0, "끼어든 추가자가 자기 유실을 보고했다")
    }

    // MARK: - 회전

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

    /// **시프트는 멱등이다.** 앞선 회전이 세대 시프트를 마치고 현재 로그를 옮기기 직전에 죽은
    /// 형상(`.1` 부재·`.2` 존재)에서 재개하면, 남은 이관만 수행하고 이미 밀어 둔 세대는 건드리지
    /// 않는다. 멱등하지 않은 구현은 `.2`를 `.3`으로 한 칸 더 밀어 **가장 오래된 세대를 조기
    /// 파괴하고 중간에 구멍을 남긴다.**
    @Test func rotationResumesInterruptedShiftWithoutDestroyingGenerations() throws {
        let dir = try tmpDir()
        let path = dir.appendingPathComponent("cc-lane.log.jsonl")
        let log = AuditLog(path: path, rotateAtBytes: 50, keptGenerations: 3)

        try Data("gen2".utf8).write(to: path.appendingPathExtension("2"))
        try Data("gen3".utf8).write(to: path.appendingPathExtension("3"))
        for i in 0..<20 { log.append(AuditEvent(event: "e\(i)", actor: .cli, fields: [:])) }
        log.rotateIfNeeded()

        #expect(FileManager.default.fileExists(atPath: path.appendingPathExtension("1").path),
                "중단 지점부터 재개하지 않아 현재 로그가 이관되지 않았다")
        #expect(try String(contentsOf: path.appendingPathExtension("2"), encoding: .utf8) == "gen2",
                "이미 밀어 둔 세대를 한 칸 더 밀었다")
        #expect(try String(contentsOf: path.appendingPathExtension("3"), encoding: .utf8) == "gen3",
                "가장 오래된 세대가 조기 파괴됐다")
    }
}
