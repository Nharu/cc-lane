import Foundation

/// 사용량 디렉터리의 `publish-request`. 계정을 등록하거나 무인 사용을 켠 쪽이 새 토큰을 쓰고, 상주 로그인 피드가
/// 다음 폴에서 직전에 소비한 토큰과 다른 토큰을 보면 정규 틱을 기다리지 않고 발행한다.
///
/// 내용은 UUID 한 줄이다. 쓰기는 원자 교체라 읽는 쪽이 반쯤 쓴 파일을 보지 않는다.
package enum PublishRequest {
    package static let fileName = "publish-request"
    /// 판독 상한. UUID 한 줄이라 이보다 크면 쓰레기다.
    static let readLimit = 4 * 1024

    /// 사용량 디렉터리 아래의 요청 파일.
    package static func file(directory: URL) -> URL {
        directory.appendingPathComponent(fileName)
    }

    /// 새 토큰을 쓴다. 디렉터리가 없으면 만든다. 권한은 600 이다.
    package static func request(directory: URL) throws {
        try StoreIO.ensureDirectory(at: directory)
        try StoreIO.writeAtomic(Data((UUID().uuidString + "\n").utf8), to: file(directory: directory),
                                permissions: .ownerReadWrite)
    }

    /// 지금의 토큰. 파일이 없거나 읽지 못했거나 내용이 UUID 한 줄이 아니면 `nil` 이다.
    package static func token(directory: URL) -> String? {
        guard case .contents(let data) = BoundedFileRead.read(file(directory: directory), limit: readLimit),
              let text = String(data: data, encoding: .utf8) else { return nil }
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.contains(where: \.isNewline), UUID(uuidString: line) != nil else { return nil }
        return line
    }
}
