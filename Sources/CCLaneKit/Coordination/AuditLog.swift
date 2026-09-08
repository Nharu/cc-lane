import Darwin
import Foundation
import os

/// append-only jsonl + 크기 기반 O(1) 회전. actor가 아닌 final class — 액터 홉 없는 동기 append를 위해.
///
/// **추가와 회전은 같은 파일 락 위에서 서로 배제된다.** 추가가 락을 취하는 이유는 순서가 아니라
/// 되감기다 — 자세한 근거는 `append`의 주석에 있다. 배타 구역은 짧다(추가는 `write` 하나,
/// 회전은 몇 번의 `rename`).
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
    /// `write(2)` 이음매. 기본값이 실제 syscall이고, 주입은 **부분 write를 결정적으로 만들기
    /// 위해서만** 존재한다 — 그 가지는 자원 압박에서만 실행되므로 이음매 없이는 어떤 테스트도
    /// 태우지 못한다(`RLIMIT_FSIZE`는 Darwin에서 파일 크기를 강제하지 않고, 강제되는 환경에서도
    /// 프로세스 전역이라 병렬 스위트의 다른 테스트를 함께 깨뜨린다).
    private let writeBytes: @Sendable (Int32, UnsafeRawPointer, Int) -> Int

    package init(path: URL,
                 rotateAtBytes: Int = 1 << 20,
                 keptGenerations: Int = 3,
                 pid: Int32 = ProcessInfo.processInfo.processIdentifier,
                 writeBytes: @escaping @Sendable (Int32, UnsafeRawPointer, Int) -> Int
                     = { Darwin.write($0, $1, $2) }) {
        self.path = path
        self.rotateAtBytes = rotateAtBytes
        self.keptGenerations = keptGenerations
        self.pid = pid
        self.writeBytes = writeBytes
    }

    /// 유실된 append 수. 0이 아니면 감사 추적에 구멍이 있다는 뜻이다.
    package var droppedAppends: Int { dropped.withLock { $0 } }

    /// best-effort append. `O_WRONLY|O_APPEND` fd에 대한 **한 줄을 한 번의 write로** 내보내므로
    /// 커널이 그 write를 EOF에 원자적으로 배치한다 — 인터리브도 찢김도 없다. 이 성질은
    /// "한 레코드 = 한 write"일 때만 성립하며, 한 레코드를 여러 write로 쪼개면 사라진다.
    ///
    /// **그 원자성 논증이 되감기를 덮지 못하므로 append는 회전과 같은 flock을 취한다.** 부분
    /// write의 되감기는 `write`·`lseek`·`ftruncate` 세 syscall이고, 「한 레코드 = 한 write」는
    /// 그중 첫째에만 적용된다. 배제 없이 두면 우리 부분 write 이후·`ftruncate` 이전에 완주한
    /// 다른 추가자의 레코드가 `end`보다 뒤에 놓여 `ftruncate(end - n)`에 함께 잘려 나간다 —
    /// syscall 순서를 그대로 재현해 26바이트가 4바이트가 되는 것을 관측했다. 그 유실은 어느
    /// 카운터에도 잡히지 않는다(피해자의 `write`는 성공을 반환했다). 되감기 **이전**의 거동인
    /// 잘린 꼬리 줄은 적어도 판독기가 볼 수 있는 손상이었으므로, 배제 없는 되감기는 되감지
    /// 않는 것보다도 나쁘다. 그래서 되감기를 지우는 대신 그것이 필요로 하는 전제를 세운다.
    ///
    /// **배제를 얻지 못하면 쓰지 않는다(fail-closed).** 배제를 못 얻은 추가자가 그냥 쓰면
    /// 그것이 곧 「락 밖에서 끼어드는 writer」가 되어 락을 쥔 쪽의 되감기에 지워진다 — 즉
    /// fail-open은 이 결함을 그대로 되살린다. 유실은 `droppedAppends`로 남는다.
    ///
    /// NON-FATAL: 실패를 삼켜 경고로 처리하고 변형 exit code에 영향을 주지 않는다. 대신 유실을
    /// `droppedAppends`로 관측 가능하게 남긴다. nonisolated sync — 액터 홉이 없다.
    package func append(_ event: AuditEvent) {
        let record = AuditRecord(ts: Self.isoTimestamp(Date()),
                                 actor: event.actor,
                                 event: event.event,
                                 pid: pid,
                                 fields: event.fields)
        guard let line = Self.encodeLine(record) else { recordDrop(); return }

        // 회전이 쓰는 것과 **같은** 락 파일이다. 회전은 `LOCK_NB`로 경합 시 skip하므로 추가가
        // 회전을 굶기지 않고, 회전이 쥔 동안의 추가는 몇 번의 `rename`만큼 기다린다. flock은
        // crash-exact라 죽은 홀더가 이 대기를 무한으로 만들지 못한다.
        let lockFd = Darwin.open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        if lockFd < 0 { recordDrop(); return }
        defer { close(lockFd) }
        if flock(lockFd, LOCK_EX) != 0 { recordDrop(); return }

        let fd = Darwin.open(path.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
        if fd < 0 { recordDrop(); return }
        defer { close(fd) }

        let written: Bool = line.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress, buffer.count > 0 else { return true }
            while true {
                let n = writeBytes(fd, base, buffer.count)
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
                // 잘라낸다. 위 배제가 「그 사이」를 없애 이 산술을 우리 바이트에만 닿게 한다.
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

    /// 추가와 회전이 **같은** 파일 위에서 배제된다는 것이 이 배제의 전부이므로 경로를 한 곳에서만
    /// 만든다. 회전은 `path`와 `path.N`만 rename하고 이 파일은 건드리지 않으므로 락의 정체가
    /// 회전을 넘어 안정적이다.
    private var lockPath: String { path.appendingPathExtension("lock").path }

    /// 크기가 임계를 넘으면 회전한다. 배제는 파생 락 파일 위의 per-rotation `flock`이 제공한다.
    package func rotateIfNeeded() {
        // (A) 순수 syscall 필터 — 정합성 역할은 없다. 권위 있는 판정은 배타 구역 안의 (C)다.
        guard currentSize() >= rotateAtBytes else { return }

        // 회전마다 fresh OFD를 연다. 첫 회전의 fd를 프로세스 수명 동안 살려두면 이후 모든 회전이
        // **자기 자신과 충돌해** (B)에서 영구 skip되어 프로세스당 회전이 1회로 멈추고(로그가 무한히
        // 자란다) 변형마다 fd가 하나씩 샌다 — 두 증상 모두 오류를 내지 않는다.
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
