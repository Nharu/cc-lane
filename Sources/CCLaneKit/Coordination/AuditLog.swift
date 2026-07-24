import Darwin
import Foundation

/// append-only jsonl + 크기 기반 O(1) 회전. actor가 아닌 final class — lock-free/no-hop append를 위해.
/// 회전만 process-local 뮤텍스(주입된 LaneLockRunner)로 회전-vs-회전을 직렬화한다.
public final class AuditLog: AuditLogWriting, @unchecked Sendable {
    private let path: URL
    private let rotateAtBytes: Int
    private let keptGenerations: Int
    private let pid: Int32
    private let runner: any LaneLockRunner

    public init(path: URL,
                rotateAtBytes: Int = 1 << 20,
                keptGenerations: Int = 3,
                pid: Int32 = ProcessInfo.processInfo.processIdentifier,
                runner: any LaneLockRunner) {
        self.path = path
        self.rotateAtBytes = rotateAtBytes
        self.keptGenerations = keptGenerations
        self.pid = pid
        self.runner = runner
    }

    /// best-effort append. O_APPEND 단일 write는 커널이 EOF에 원자 배치(교차프로세스에도 인터리브/찢김 없음, flock 불요).
    /// NON-FATAL: 실패를 삼켜 경고로. nonisolated sync — lock-free, 액터 홉 없음. ts/pid는 내부 주입 → AuditRecord.
    public func append(_ event: AuditEvent) {
        let record = AuditRecord(ts: Self.isoTimestamp(Date()),
                                 actor: event.actor,
                                 event: event.event,
                                 pid: pid,
                                 fields: event.fields)
        guard let line = Self.encodeLine(record) else { return }
        let fd = Darwin.open(path.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
        if fd < 0 { return }
        defer { close(fd) }
        line.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress, buffer.count > 0 else { return }
            var offset = 0
            while offset < buffer.count {
                let n = write(fd, base + offset, buffer.count - offset)
                if n < 0 { if errno == EINTR { continue }; return }
                offset += n
            }
        }
    }

    /// withLaneLock 트랜잭션 끝에서 호출. 크기 ≥ rotateAtBytes면 process-local 뮤텍스 하에 회전.
    public func rotateIfNeeded() {
        var info = stat()
        if stat(path.path, &info) != 0 { return }
        if info.st_size < Int64(rotateAtBytes) { return }
        runner.withLaneLockHeld {
            // 회전-vs-회전만 배제 대상. .k → .(k+1) 시프트(오래된 최상위 세대는 덮여 드롭), current → .1.
            var k = keptGenerations - 1
            while k >= 1 {
                _ = rename(rotatedPath(k).path, rotatedPath(k + 1).path)
                k -= 1
            }
            _ = rename(path.path, rotatedPath(1).path)
        }
    }

    private func rotatedPath(_ generation: Int) -> URL {
        path.appendingPathExtension(String(generation))
    }

    private static func isoTimestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter.string(from: date)
    }

    private static func encodeLine(_ record: AuditRecord) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard var data = try? encoder.encode(record) else { return nil }
        data.append(0x0A)
        return data
    }
}
