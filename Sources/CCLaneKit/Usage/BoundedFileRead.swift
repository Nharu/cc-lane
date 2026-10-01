import Darwin
import Foundation

/// 상한까지만 읽은 결과.
enum BoundedRead: Equatable {
    /// 열거나 읽지 못했다.
    case unavailable
    /// 상한보다 한 바이트 이상 길다. 상한+1 바이트에 닿은 순간 멈췄으므로 내용은 버린다.
    case oversize
    /// 상한 이하의 전체 내용.
    case contents(Data)
}

/// 조각 공급 이음매가 한 번에 내는 결과.
enum ChunkResult: Equatable {
    /// 비어 있지 않고, 요청 크기 이하.
    case bytes(Data)
    case endOfFile
    case failed
}

/// 상한까지만 읽는 판독기.
///
/// 트래커 plist 는 다른 프로세스가 쓰는 파일이라 크기를 믿지 않는다. 전체를 메모리에 올리기 전에
/// 상한+1 바이트에서 멈추므로, 커진 파일이 발행 한 번을 무한정 붙잡지 못한다.
enum BoundedFileRead {
    /// 트래커 plist 의 상한(4 MiB).
    static let trackerPlistLimit = 4 * 1024 * 1024

    /// 파일을 상한까지만 읽는다. 열기 실패와 디렉터리 읽기 실패는 모두 `.unavailable` 이다.
    static func read(_ url: URL, limit: Int) -> BoundedRead {
        let fd = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.open(path, O_RDONLY | O_CLOEXEC)
        }
        if fd < 0 { return .unavailable }
        defer { close(fd) }
        return read(limit: limit) { maxCount in
            var buffer = [UInt8](repeating: 0, count: maxCount)
            while true {
                let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, maxCount) }
                if count > 0 { return .bytes(Data(buffer[0..<count])) }
                if count == 0 { return .endOfFile }
                if errno == EINTR { continue }
                return .failed
            }
        }
    }

    /// 이음매에서 조각을 받아 상한까지만 모은다.
    ///
    /// 한 번에 요청하는 양은 `limit + 1 − total` 이라 전체 요청량은 `limit + 1` 을 넘지 않는다.
    /// `total == limit + 1` 이 되면 더 부르지 않고 `.oversize` 다. 요청보다 긴 조각과 빈 조각은 계약
    /// 위반이라 `.unavailable` 이다 — 빈 조각을 다시 요청하지 않으므로 이음매가 빈 조각을 거듭 내도
    /// 판독은 끝난다.
    static func read(limit: Int, next: (_ maxCount: Int) -> ChunkResult) -> BoundedRead {
        var collected = Data()
        while true {
            let request = limit + 1 - collected.count
            switch next(request) {
            case .bytes(let chunk):
                guard !chunk.isEmpty, chunk.count <= request else { return .unavailable }
                collected.append(chunk)
                if collected.count == limit + 1 { return .oversize }
            case .endOfFile:
                return .contents(collected)
            case .failed:
                return .unavailable
            }
        }
    }
}
