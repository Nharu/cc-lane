import Foundation

/// 교차프로세스 flock 검증용 python3 헬퍼. macOS엔 flock(1) CLI가 없어 python3 fcntl.flock으로
/// BSD flock(2)을 1:1 구동한다. 스크립트를 런타임 tmp에 쓰고 Process로 spawn하며, stdout 줄
/// 프로토콜로 홀더 준비를 동기화한다. 전부 tmp 락파일 — 자격증명 무접촉.
enum FlockHelper {
    static let script = """
    import sys, os, fcntl, time
    cmd = sys.argv[1]
    path = sys.argv[2]
    fd = os.open(path, os.O_CREAT | os.O_RDWR, 0o600)
    if cmd == "hold":
        secs = float(sys.argv[3]) if len(sys.argv) > 3 else 3.0
        fcntl.flock(fd, fcntl.LOCK_EX)
        sys.stdout.write("ACQUIRED\\n"); sys.stdout.flush()
        time.sleep(secs)
    elif cmd == "try":
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            sys.stdout.write("ACQUIRED\\n"); sys.stdout.flush()
        except BlockingIOError:
            sys.stdout.write("BUSY\\n"); sys.stdout.flush()
    """

    /// 스크립트를 tmp에 실체화한다. `trash`에 등록해 스위트가 끝나면 함께 지운다 —
    /// 등록하지 않으면 실행마다 파일이 하나씩 쌓인다.
    static func materialize(trash: FixtureTrash? = nil) throws -> URL {
        let url = testTemporaryRoot
            .appendingPathComponent("cc-lane-flock-\(UUID().uuidString).py")
        try Data(script.utf8).write(to: url)
        trash?.track(url)
        return url
    }

    /// `try` 서브커맨드를 실행하고 "ACQUIRED"/"BUSY"를 반환. 기동·종료 대기·출력 수집을 한 전용
    /// 스레드에서 끝낸다 — python 기동을 기다리는 동안 협력 워커를 붙잡지 않는다.
    static func probe(scriptURL: URL, lockPath: String) async throws -> String {
        try await OffPool.run("cc-lane.test.flock-probe") {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = ["python3", scriptURL.path, "try", lockPath]
            let pipe = Pipe()
            process.standardOutput = pipe
            try process.run()
            process.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    /// `hold`를 백그라운드로 시작하고 "ACQUIRED"가 나올 때까지 기다린 뒤 홀더를 반환한다.
    ///
    /// 기동·준비 대기·수확을 **한 전용 스레드**가 맡는다. 협력 워커에서 부른 `waitUntilExit`가 홀더가
    /// 이미 사라진 뒤에도 돌아오지 않은 채 실행 전체를 멈춘 것이 STRICT 직렬 실행에서 관측됐다 —
    /// 기동한 스레드와 수확하는 스레드를 같게 두고, 그 스레드를 협력 풀 밖에 둔다.
    static func startHolder(scriptURL: URL, lockPath: String, seconds: Double) async throws -> FlockHolder {
        try await startHolder(scriptURL: scriptURL, lockPath: lockPath, seconds: seconds, onAcquired: {}).holder
    }

    /// `startHolder`와 같되, "ACQUIRED"를 본 **그 전용 스레드에서 곧바로** `onAcquired`를 실행하고 그 결과를
    /// 홀더와 함께 돌려준다.
    ///
    /// 홀더의 보유 시간은 홀더 자신의 "ACQUIRED"부터 흐른다. 그 뒤의 준비를 테스트 태스크에서 하면 태스크가
    /// 협력 스레드를 다시 얻을 때까지의 재개 홉이 보유 시간을 잠식한다 — 폭 1인 STRICT 실행에서는 그 홉만으로
    /// 보유 시간이 다 지나간다. 경합 전제를 세우는 준비는 이 훅에 둔다.
    static func startHolder<T: Sendable>(scriptURL: URL, lockPath: String, seconds: Double,
                                         onAcquired: @escaping @Sendable () -> T) async throws -> (holder: FlockHolder, arranged: T) {
        try await withCheckedThrowingContinuation { (started: CheckedContinuation<(holder: FlockHolder, arranged: T), any Error>) in
            let thread = Thread {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                process.arguments = ["python3", scriptURL.path, "hold", lockPath, String(seconds)]
                let pipe = Pipe()
                process.standardOutput = pipe
                do {
                    try process.run()
                } catch {
                    started.resume(throwing: error)
                    return
                }
                let handle = pipe.fileHandleForReading
                var accumulated = Data()
                while !String(decoding: accumulated, as: UTF8.self).contains("ACQUIRED") {
                    let chunk = handle.availableData
                    if chunk.isEmpty { break }
                    accumulated.append(chunk)
                }
                let holder = FlockHolder(process: process)
                let arranged = onAcquired()
                started.resume(returning: (holder: holder, arranged: arranged))
                holder.waitForReapRequest()
                process.waitUntilExit()
                holder.markReaped()
            }
            thread.name = "cc-lane.test.flock-holder"
            thread.stackSize = 512 * 1024
            thread.start()
        }
    }
}

/// 실행 중인 flock 홀더. 수확은 홀더를 기동한 전용 스레드가 한다 — 테스트는 요청하거나 기다릴 뿐이다.
final class FlockHolder: @unchecked Sendable {
    let processIdentifier: pid_t
    private let process: Process
    private let reapRequest = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var requested = false
    private var reaped = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    fileprivate init(process: Process) {
        self.process = process
        self.processIdentifier = process.processIdentifier
    }

    var isRunning: Bool { process.isRunning }

    /// 수확을 요청하고 기다리지 않는다. `defer`는 `await`할 수 없으므로 정리 경로는 이것을 쓴다 —
    /// 시그널은 호출자가 먼저 보낸다.
    func release() {
        lock.lock()
        let first = !requested
        requested = true
        lock.unlock()
        if first { reapRequest.signal() }
    }

    /// 수확이 끝날 때까지 기다린다. 홀더가 사라진 뒤의 상태를 단언하는 테스트가 쓴다.
    func reap() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if reaped {
                lock.unlock()
                continuation.resume()
                return
            }
            waiters.append(continuation)
            lock.unlock()
            release()
        }
    }

    fileprivate func waitForReapRequest() { reapRequest.wait() }

    fileprivate func markReaped() {
        lock.lock()
        reaped = true
        let pending = waiters
        waiters = []
        lock.unlock()
        for continuation in pending { continuation.resume() }
    }
}
