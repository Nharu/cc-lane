import Darwin
import Foundation
import os

/// append-only jsonl + 크기 기반 O(1) 회전. actor가 아닌 final class — lock-free/no-hop append를 위해.
///
/// 회전은 회전마다 여는 fresh open file description 위의 `flock`으로 스스로 배제한다. 그 배타 구역이
/// 교차프로세스와 in-process 양쪽을 동시에 직렬화하므로(같은 프로세스가 두 description을 열면 서로
/// 충돌한다) 주입 배제 프리미티브가 필요 없다.
///
/// **이 conformer가 프로토콜보다 강하게 보장하는 것**: 회전은 `N` 세대의 파일 시프트로 수행되고,
/// 시프트는 **멱등**이라 홀더가 시프트 도중 죽어도 다음 호출자가 그 지점부터 이어서 완주한다.
/// 따라서 크래시 창에서 보존 세대가 얕아지거나 중간 세대에 구멍이 생기지 않는다. 이 문장은 세대
/// 파일 시프트를 쓰는 이 구현의 사실이며 `AuditLogWriting`의 요구가 아니다 — 프로토콜로 올리면
/// 다른 방식으로 회전하는 conformer가 거짓 계약을 상속한다.
package final class AuditLog: AuditLogWriting, Sendable {
    private let path: URL
    /// **soft threshold**다. 경합 시 회전은 skip되고 다음 호출자가 수행하므로 로그는 이 값을
    /// 오버슈트할 수 있다. 보장되는 불변식은 "로그가 무한히 자라지 않는다"이지
    /// "로그가 이 값을 넘지 않는다"가 아니다.
    private let rotateAtBytes: Int
    private let keptGenerations: Int
    private let pid: Int32
    /// append가 실패해 유실된 레코드 수. append는 계약상 throw하지 않으므로, 자원 압박에서
    /// 조용히 사라진 기록의 존재는 이 카운터로만 관측된다(앱의 대응 정책은 상위 계층 소관).
    private let dropped = OSAllocatedUnfairLock<Int>(initialState: 0)

    package init(path: URL,
                 rotateAtBytes: Int = 1 << 20,
                 keptGenerations: Int = 3,
                 pid: Int32 = ProcessInfo.processInfo.processIdentifier) {
        self.path = path
        self.rotateAtBytes = rotateAtBytes
        self.keptGenerations = keptGenerations
        self.pid = pid
    }

    /// 유실된 append 수. 0이 아니면 감사 추적에 구멍이 있다는 뜻이다.
    package var droppedAppends: Int { dropped.withLock { $0 } }

    /// best-effort append. `O_WRONLY|O_APPEND` fd에 대한 **한 줄을 한 번의 write로** 내보내므로
    /// 커널이 그 write를 EOF에 원자적으로 배치한다 — 교차프로세스에도 인터리브·찢김이 없고 flock이
    /// 불요하다. 이 성질은 "한 레코드 = 한 write"일 때만 성립하며, 한 레코드를 여러 write로 쪼개면
    /// 사라진다. 부분 꼬리 줄만 크래시 위험으로 남는다(파싱 실패 줄은 읽는 쪽이 skip).
    ///
    /// NON-FATAL: 실패를 삼켜 경고로 처리하고 변형 exit code에 영향을 주지 않는다. 대신 유실을
    /// `droppedAppends`로 관측 가능하게 남긴다. nonisolated sync — lock-free이며 액터 홉이 없다.
    package func append(_ event: AuditEvent) {
        let record = AuditRecord(ts: Self.isoTimestamp(Date()),
                                 actor: event.actor,
                                 event: event.event,
                                 pid: pid,
                                 fields: event.fields)
        guard let line = Self.encodeLine(record) else { recordDrop(); return }
        let fd = Darwin.open(path.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
        if fd < 0 { recordDrop(); return }
        defer { close(fd) }

        let written: Bool = line.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress, buffer.count > 0 else { return true }
            while true {
                let n = write(fd, base, buffer.count)
                if n == buffer.count { return true }
                if n < 0 && errno == EINTR { continue }
                // 부분 write는 원자성 전제가 깨진 것이므로 성공으로 셈하지 않는다. 그리고 **이미
                // 들어간 앞부분을 되감는다** — 남겨 두면 다음 레코드가 잘린 꼬리에 이어붙어 실제
                // 손상이 둘(잘린 레코드 + 뒤엉킨 다음 레코드)이 되는데 `droppedAppends`는 하나만
                // 센다. 그 카운터가 감사 유실의 유일한 관측 창구라 과소 계상은 계약 자체를 깬다.
                //
                // 되감을 위치는 `O_APPEND` write가 끝난 자리에서 쓴 바이트 수를 뺀 값이다 —
                // write 이전에 잰 크기가 아니다. `O_APPEND`는 write 시점의 EOF에 배치하므로
                // 그 사이 다른 writer가 끼어들었으면 사전 측정값은 그 writer의 레코드를 함께
                // 잘라낸다.
                if n > 0 {
                    let end = lseek(fd, 0, SEEK_CUR)
                    if end >= 0 { _ = ftruncate(fd, end - off_t(n)) }
                }
                return false
            }
        }
        if !written { recordDrop() }
    }

    private func recordDrop() { dropped.withLock { $0 += 1 } }

    /// 크기가 임계를 넘으면 회전한다. 배제는 파생 락 파일 위의 per-rotation `flock`이 제공한다.
    package func rotateIfNeeded() {
        // (A) 순수 syscall 필터 — 정합성 역할은 없다. 권위 있는 판정은 배타 구역 안의 (C)다.
        guard currentSize() >= rotateAtBytes else { return }

        // 회전마다 fresh OFD를 연다. 첫 회전의 fd를 프로세스 수명 동안 살려두면 이후 모든 회전이
        // **자기 자신과 충돌해** (B)에서 영구 skip되어 프로세스당 회전이 1회로 멈추고(로그가 무한히
        // 자란다) 변형마다 fd가 하나씩 샌다 — 두 증상 모두 오류를 내지 않는다.
        let lockPath = path.appendingPathExtension("lock").path
        let fd = Darwin.open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        if fd < 0 { return }
        defer { close(fd) }   // 세 반환 경로 전부가 닫아야 한다

        // (B) 경합 시 skip. 굶지 않는다 — 이 호출자는 회전을 *수행할* 필요가 없고 회전이
        // *일어나 있기만* 하면 되며, 승자가 지금 그것을 하고 있다. 홀더가 시프트 도중 죽어도
        // flock은 crash-exact라 다음 호출자가 이어서 완료한다.
        if flock(fd, LOCK_EX | LOCK_NB) != 0 { return }

        // (C) 권위 있는 재검사. 이것이 없으면 두 프로세스가 (A)를 통과한 뒤 직렬화돼 패자가
        // stale 2차 시프트를 수행하고, 그 결과는 아무것도 하지 않느니만 못하다.
        // fstat이 아니라 **경로 stat**이어야 한다 — 보유 fd는 rename 이전 inode를 가리킨다.
        guard currentSize() >= rotateAtBytes else { return }

        // (D) 시프트는 멱등이다. `.1`이 없는데 `.2`가 있으면 앞선 회전이 세대 시프트를 마치고
        // 현재 로그를 `.1`로 옮기기 **직전에** 죽은 것이다. 그 상태에서 시프트를 다시 돌면
        // 방금 밀어 둔 세대를 한 칸 더 밀어 가장 오래된 세대를 조기 파괴하고 중간에 구멍을 남긴다.
        // 그래서 중단 흔적을 감지해 그 지점부터 재개한다.
        if !interruptedAfterShift() {
            var generation = keptGenerations - 1
            while generation >= 1 {
                _ = rename(rotatedPath(generation).path, rotatedPath(generation + 1).path)
                generation -= 1
            }
        }
        _ = rename(path.path, rotatedPath(1).path)

        _ = flock(fd, LOCK_UN)   // close도 해제하지만 의도를 남긴다
    }

    /// 세대 시프트는 끝났고 현재 로그 이관만 남은 중단 상태인가.
    ///
    /// `keptGenerations`가 1이면 시프트 자체가 없으므로 중단 상태도 없다.
    private func interruptedAfterShift() -> Bool {
        guard keptGenerations >= 2 else { return false }
        return !exists(rotatedPath(1)) && exists(rotatedPath(2))
    }

    private func exists(_ url: URL) -> Bool {
        var info = stat()
        return stat(url.path, &info) == 0
    }

    /// 경로 기준 현재 크기. 부재는 0으로 본다.
    private func currentSize() -> Int {
        var info = stat()
        if stat(path.path, &info) != 0 { return 0 }
        return Int(info.st_size)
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
