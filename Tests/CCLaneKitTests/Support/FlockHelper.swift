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
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("cc-lane-flock-\(UUID().uuidString).py")
        try Data(script.utf8).write(to: url)
        trash?.track(url)
        return url
    }

    /// `try` 서브커맨드를 동기 실행하고 "ACQUIRED"/"BUSY"를 반환.
    static func probe(scriptURL: URL, lockPath: String) throws -> String {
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

    /// `hold`를 백그라운드로 시작하고 "ACQUIRED"가 나올 때까지 대기 후 실행 중 Process를 반환.
    static func startHolder(scriptURL: URL, lockPath: String, seconds: Double) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", scriptURL.path, "hold", lockPath, String(seconds)]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let handle = pipe.fileHandleForReading
        var accumulated = Data()
        while !String(decoding: accumulated, as: UTF8.self).contains("ACQUIRED") {
            let chunk = handle.availableData
            if chunk.isEmpty { break }
            accumulated.append(chunk)
        }
        return process
    }
}
