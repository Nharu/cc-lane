import Darwin
import Foundation

/// 임대 소유 프로세스의 관측. 시험은 이 프로토콜의 가짜로 pid 재사용·죽은 소유자를 만든다.
protocol ProcessProbing: Sendable {
    /// pid 가 지금 존재하는지.
    func isAlive(_ pid: pid_t) -> Bool
    /// 그 프로세스의 시작 시각(epoch 초, 내림). 알 수 없으면 `nil`.
    func startEpochSecond(of pid: pid_t) -> Int64?
}

/// 운영 구현. **자식 프로세스를 띄우지 않는다** — `kill(pid, 0)` 과 `sysctl(KERN_PROC_PID)` 로
/// 커널에 직접 묻는다. 기록자는 `ps` 로 지문을 만들지만, 판독 쪽이 `ps` 를 띄우면 변형 경로 앞에
/// 상한 없는 자식이 하나 더 생긴다.
struct SystemProcessProbe: ProcessProbing {
    init() {}

    func isAlive(_ pid: pid_t) -> Bool {
        // 0 이하는 프로세스 그룹·전체를 뜻한다. 신호 0 이라도 그 의미로 묻지 않는다.
        guard pid > 0 else { return false }
        if kill(pid, 0) == 0 { return true }
        // 권한이 없다는 것은 프로세스가 있다는 뜻이다.
        return errno == EPERM
    }

    func startEpochSecond(of pid: pid_t) -> Int64? {
        guard pid > 0 else { return nil }
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        let rc = sysctl(&mib, u_int(mib.count), &info, &size, nil, 0)
        guard rc == 0, size > 0 else { return nil }
        return Int64(info.kp_proc.p_un.__p_starttime.tv_sec)
    }
}

/// 기록자가 싣는 프로세스 지문의 판독.
///
/// 지문은 C 로캘 `ps -o lstart=` 의 출력을 공백 정규화한 문자열이다(예: `Fri Sep 4 00:35:25 2026`).
/// **기록자의 지역 시각이며 시간대가 실리지 않는다.** 그래서 이 판독은 문자열을 UTC 로 읽은
/// 「벽시계 초」를 돌려주고, 실제 시작 시각과의 차이가 시간대 오프셋 꼴인지는 호출자가 본다 —
/// 판독 쪽이 자기 시간대를 가정하면 기록자와 판독자의 시간대가 다를 때 살아 있는 소유자를 pid
/// 재사용으로 오판한다.
enum ProcessFingerprint {
    static func wallClockSeconds(_ fingerprint: String) -> Int64? {
        let normalized = fingerprint.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !normalized.isEmpty else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "EEE MMM d HH:mm:ss yyyy"
        guard let date = formatter.date(from: normalized) else { return nil }
        return Int64(date.timeIntervalSince1970.rounded(.down))
    }

    /// 두 시각의 차이가 시간대 해석 차이로 설명되는지 — 15분의 배수이고 26시간 이내.
    /// 실재하는 시간대 오프셋은 전부 15분 단위이며 -12시간에서 +14시간 사이다.
    static func differenceIsTimeZoneOffset(_ difference: Int64) -> Bool {
        abs(difference) <= 26 * 3600 && difference % 900 == 0
    }
}

/// 임대가 살아 있는지.
///
/// 살아 있지 않다고 판정하는 경우는 둘뿐이다 — 소유 pid 가 죽었거나, 지문이 해석되고 그 pid 의
/// 실제 시작 시각과 시간대 차이로 설명되지 않게 다를 때(pid 재사용). **그 밖은 전부 살아 있다.**
/// pid 가 없거나 지문을 해석할 수 없으면 「죽었다」를 증명할 근거가 없는 것이고, 이 판정이 틀리는
/// 방향이 「살아 있는 임대를 쥔 디렉터리를 재바인딩」이면 되돌릴 수 없다.
enum LeaseLiveness {
    static func isLive(_ lease: LeaseRecord, probe: any ProcessProbing) -> Bool {
        guard let pid = lease.ownerPid else { return true }
        guard probe.isAlive(pid) else { return false }
        guard let fingerprint = lease.ownerFingerprint,
              let recorded = ProcessFingerprint.wallClockSeconds(fingerprint),
              let actual = probe.startEpochSecond(of: pid)
        else { return true }
        return ProcessFingerprint.differenceIsTimeZoneOffset(recorded - actual)
    }
}
