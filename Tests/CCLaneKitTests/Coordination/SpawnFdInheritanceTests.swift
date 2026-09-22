import Testing
import Foundation
import Darwin
import CCLaneKit

/// 프로덕션 스포너의 자식이 **이 모듈 밖에서 연** non-CLOEXEC 기술자를 상속하지 않는다.
///
/// 이 모듈이 여는 fd는 전부 `O_CLOEXEC`이라 그것만 재면 스포너의 성질이 아니라 호출처의 규율을
/// 잰다. 여기서는 일부러 `FD_CLOEXEC` 없이 연 기술자를 두고, 그것이 자식에 닿는지를 자식 안에서
/// 판정한다. Foundation `Pipe`의 두 fd를 겨누는 테스트는 같은 프로세스의 `SecuritySpawn`이
/// 자격 증명 출력을 받는 파이프와 같은 종류다.
///
/// 대조군이 하중을 진다. 같은 기술자를 상속을 막지 않는 `InheritingSpawn`으로 띄운 탐침이
/// `INHERITED`를 내지 못하면, 아래 `NOT_INHERITED`는 탐침이 아무것도 못 보는 탓일 수 있어 공허하다.
@Suite struct SpawnFdInheritanceTests {
    private let trash = FixtureTrash()

    /// `FD_CLOEXEC` 없이 연 읽기 전용 fd. 호출자가 닫는다.
    private func openInheritableFile() throws -> (fd: Int32, dev: String, ino: String) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("cc-lane-inherit-\(UUID().uuidString)")
        try Data("x".utf8).write(to: url)
        trash.track(url)
        let fd = open(url.path, O_RDONLY)
        try #require(fd >= 0, "파일을 열지 못했다 errno=\(errno)")
        try #require(fcntl(fd, F_GETFD) & FD_CLOEXEC == 0, "전제 불성립: fd에 FD_CLOEXEC이 이미 서 있다")
        let identity = try #require(CloexecProbe.identity(ofDescriptor: fd), "fd를 fstat하지 못했다")
        return (fd, identity.dev, identity.ino)
    }

    /// 스포너의 동기 코어를 직접 부르지 않고 `BoundChildSpawner`를 지난다. 그 코어는 상한까지
    /// blocking하므로 협력 워커에서 부르면 풀이 그만큼 좁아지고, 같은 실행의 무관한 벽시계 테스트가
    /// 굶어 빨개진다(`Seam.swift`의 `run` doc이 이 금지의 근거다).
    private func probeViaProductionSpawner(script: URL, fd: Int32, dev: String, ino: String) async throws -> String {
        let result = try await BoundChildSpawner(spawner: ProcessGroupSpawner(), timeout: .seconds(20))
            .run("/usr/bin/env", arguments: ["python3", script.path, String(fd), dev, ino])
        #expect(result.exitCode == 0,
                "탐침이 비정상 종료했다 — \(String(decoding: result.stderr, as: UTF8.self))")
        return String(decoding: result.stdout, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @Test func productionSpawnerDoesNotPassNonCloexecFd() async throws {
        let file = try openInheritableFile()
        defer { close(file.fd) }
        let script = try CloexecProbe.materialize(trash: trash)

        let verdict = try await probeViaProductionSpawner(script: script, fd: file.fd, dev: file.dev, ino: file.ino)
        #expect(verdict == CloexecProbe.notInherited,
                "FD_CLOEXEC 없는 fd가 프로덕션 스포너의 자식에게 상속됐다 — 판정 '\(verdict)'")
    }

    /// 대조군. 같은 조건의 fd를 상속을 막지 않는 경로로 띄우면 탐침이 그것을 본다.
    @Test func inheritingSpawnPassesNonCloexecFd() async throws {
        let file = try openInheritableFile()
        defer { close(file.fd) }
        let script = try CloexecProbe.materialize(trash: trash)

        let result = try await InheritingSpawn.run(
            "/usr/bin/env",
            arguments: ["python3", script.path, String(file.fd), file.dev, file.ino],
            timeout: 20)
        #expect(!result.timedOut, "탐침이 상한 안에 끝나지 않았다")
        #expect(result.exitCode == 0, "탐침이 비정상 종료했다 — exit \(result.exitCode)")
        #expect(result.stdout == CloexecProbe.inherited,
                "대조군이 상속을 관측하지 못했다 — 탐침의 판별력이 없으므로 프로덕션 쪽 판정은 공허하다. 판정 '\(result.stdout)'")
    }

    @Test func productionSpawnerDoesNotPassFoundationPipeFds() async throws {
        let pipe = Pipe()
        let readFd = pipe.fileHandleForReading.fileDescriptor
        let writeFd = pipe.fileHandleForWriting.fileDescriptor
        defer {
            try? pipe.fileHandleForReading.close()
            try? pipe.fileHandleForWriting.close()
        }
        let script = try CloexecProbe.materialize(trash: trash)

        for (name, fd) in [("read", readFd), ("write", writeFd)] {
            let identity = try #require(CloexecProbe.identity(ofDescriptor: fd), "\(name) fd를 fstat하지 못했다")
            let verdict = try await probeViaProductionSpawner(script: script, fd: fd, dev: identity.dev, ino: identity.ino)
            #expect(verdict == CloexecProbe.notInherited,
                    "Foundation Pipe의 \(name) fd가 프로덕션 스포너의 자식에게 상속됐다 — 판정 '\(verdict)'")
        }
    }
}
