import Testing
import Foundation
import Dispatch
import CCLaneKit

@Suite struct AuditLogTests {
    private func tmpDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cc-lane-audit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func appendWritesParseableJsonLines() throws {
        let dir = try tmpDir()
        let path = dir.appendingPathComponent("cc-lane.log.jsonl")
        let log = AuditLog(path: path, rotateAtBytes: 1 << 30, pid: 4242, runner: RotationGuard())
        log.append(AuditEvent(event: "swap_started", actor: .menubar, fields: ["lane": .string("cc")]))
        log.append(AuditEvent(event: "swap_done", actor: .scheduler, fields: ["gen": .int(2)]))

        let lines = String(decoding: try Data(contentsOf: path), as: UTF8.self)
            .split(separator: "\n", omittingEmptySubsequences: true)
        #expect(lines.count == 2)
        let first = try JSONDecoder().decode(AuditRecord.self, from: Data(lines[0].utf8))
        #expect(first.event == "swap_started")
        #expect(first.actor == .menubar)
        #expect(first.pid == 4242)
        #expect(!first.ts.isEmpty)
    }

    @Test func rotationShiftsGenerationsAndResetsCurrent() throws {
        let dir = try tmpDir()
        let path = dir.appendingPathComponent("cc-lane.log.jsonl")
        let log = AuditLog(path: path, rotateAtBytes: 50, keptGenerations: 3, pid: 1, runner: RotationGuard())
        for i in 0..<20 { log.append(AuditEvent(event: "event-\(i)", actor: .cli, fields: [:])) }
        log.rotateIfNeeded()

        #expect(FileManager.default.fileExists(atPath: path.appendingPathExtension("1").path))
        // 회전 후 현재 로그는 inode 스왑으로 비어 있다가 새 append로 다시 채워진다.
        let afterRotate = (try? Data(contentsOf: path))?.count ?? 0
        log.append(AuditEvent(event: "post-rotate", actor: .cli, fields: [:]))
        let afterAppend = try Data(contentsOf: path).count
        #expect(afterRotate == 0)
        #expect(afterAppend > 0)
    }

    @Test func appendToUnwritablePathIsNonFatal() {
        let bad = FileManager.default.temporaryDirectory
            .appendingPathComponent("cc-lane-missing-\(UUID().uuidString)")
            .appendingPathComponent("log.jsonl")   // 부모 디렉토리 부재
        let log = AuditLog(path: bad, runner: RotationGuard())
        log.append(AuditEvent(event: "x", actor: .cli, fields: [:]))   // throw/크래시 없어야 함
        #expect(!FileManager.default.fileExists(atPath: bad.path))
    }

    @Test func concurrentAppendsProduceNoTornLines() throws {
        let dir = try tmpDir()
        let path = dir.appendingPathComponent("cc-lane.log.jsonl")
        let log = AuditLog(path: path, rotateAtBytes: 1 << 30, pid: 7, runner: RotationGuard())
        let writers = 8, perWriter = 200
        DispatchQueue.concurrentPerform(iterations: writers) { w in
            for i in 0..<perWriter {
                log.append(AuditEvent(event: "w\(w)-\(i)", actor: .cli, fields: ["w": .int(w), "i": .int(i)]))
            }
        }
        let lines = String(decoding: try Data(contentsOf: path), as: UTF8.self)
            .split(separator: "\n", omittingEmptySubsequences: true)
        #expect(lines.count == writers * perWriter)
        for line in lines {
            #expect((try? JSONDecoder().decode(AuditRecord.self, from: Data(line.utf8))) != nil)
        }
    }
}
