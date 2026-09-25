import Foundation
import Dispatch

/// config 가 든 **디렉터리**를 감시해, 그 안의 대상 파일이 바뀔 때마다 알린다.
///
/// 파일의 fd 에 묶인 감시는 `rename(2)` 원자 교체 한 번에 옛 inode 를 붙든 채 영구히 귀머거리가
/// 된다 — 그러면서도 정상으로 보인다. 원자 교체는 디렉터리 항목을 바꾸므로 디렉터리의 `.write`
/// 는 교체마다 발화한다. 그래서 디렉터리 감시가 주 경로다.
///
/// 편집기가 파일을 **제자리에서** 고치면 디렉터리 항목이 바뀌지 않아 디렉터리 감시가 듣지 못한다.
/// 그 경우를 위해 지금 그 이름에 있는 파일도 함께 감시하되, 디렉터리 이벤트마다 그 감시를 새
/// inode 로 다시 건다 — 파일 감시는 보조이고, 교체 뒤에도 살아 있는 것은 디렉터리 감시 덕분이다.
///
/// 알림은 「무언가 바뀌었을 수 있다」일 뿐이다. 소비자는 매번 파일을 새로 읽는다.
///
/// 상태는 전부 `queue` 에 갇혀 있다. `start`·`cancel` 은 그 큐 밖에서 불러야 한다.
final class ConfigDirectoryWatcher: @unchecked Sendable {
    enum WatchError: Error, Equatable, Sendable {
        case openFailed(path: String, errno: Int32)
    }

    private let directory: URL
    private let fileName: String
    private let queue: DispatchQueue
    private let onChange: @Sendable () -> Void

    private var directorySource: DispatchSourceFileSystemObject?
    private var fileSource: DispatchSourceFileSystemObject?

    init(file: URL, queue: DispatchQueue, onChange: @escaping @Sendable () -> Void) {
        self.directory = file.deletingLastPathComponent()
        self.fileName = file.lastPathComponent
        self.queue = queue
        self.onChange = onChange
    }

    deinit {
        directorySource?.cancel()
        fileSource?.cancel()
    }

    func start() throws(WatchError) {
        let result: Result<Void, WatchError> = queue.sync {
            guard directorySource == nil else { return .success(()) }
            let fd = open(directory.path, O_EVTONLY)
            guard fd >= 0 else { return .failure(.openFailed(path: directory.path, errno: errno)) }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd, eventMask: [.write], queue: queue)
            source.setEventHandler { [weak self] in self?.changed() }
            source.setCancelHandler { close(fd) }
            directorySource = source
            source.resume()
            rearmFileSource()
            return .success(())
        }
        try result.get()
    }

    func cancel() {
        queue.sync {
            directorySource?.cancel()
            directorySource = nil
            fileSource?.cancel()
            fileSource = nil
        }
    }

    /// 감시 중인가. 시험과 기동 소유 단언이 읽는다.
    var isWatching: Bool { queue.sync { directorySource != nil } }

    private func changed() {
        rearmFileSource()
        onChange()
    }

    /// 지금 그 이름에 있는 파일에 보조 감시를 다시 건다. 파일이 없으면 걸지 않는다 —
    /// 파일이 생기면 디렉터리 이벤트가 이 함수를 다시 부른다.
    private func rearmFileSource() {
        fileSource?.cancel()
        fileSource = nil
        let path = directory.appendingPathComponent(fileName).path
        let fd = open(path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .extend], queue: queue)
        source.setEventHandler { [weak self] in self?.onChange() }
        source.setCancelHandler { close(fd) }
        fileSource = source
        source.resume()
    }
}
