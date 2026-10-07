import Foundation

/// 스케줄러 상태 파일의 자리. 모두 `<vaultRoot>/scheduler/` 아래에 있다.
struct SchedulerPaths: Sendable, Equatable {
    let directory: URL
    let latchFile: URL
    let envelopeFile: URL

    init(vaultRoot: URL) {
        directory = vaultRoot.appendingPathComponent("scheduler", isDirectory: true)
        latchFile = directory.appendingPathComponent("safe-idle.latch.json")
        envelopeFile = directory.appendingPathComponent("envelope.json")
    }

    /// 디렉터리를 모드 0700 으로 만든다. 이미 있으면 무해하다.
    func ensureDirectory() throws {
        try StoreIO.ensureDirectory(at: directory, permissions: .ownerAll)
    }
}
