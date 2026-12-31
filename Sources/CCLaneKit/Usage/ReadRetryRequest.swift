import Foundation

/// 사용량 디렉터리의 `read-retry-request`. 메뉴에서 「지금 다시 읽기」를 누르면 앱이 계정과 누른 시각을 쓰고,
/// 수집기와 로그인 피드가 읽어 그 계정의 자격 읽기를 보류가 끝나기 전에 한 번 다시 시도한다.
///
/// 읽는 쪽은 처리했다는 표시를 남기지 않는다. 요청이 끝났는지는 누른 시각과 마지막 시도 시각을 견주어 안다.
/// 쓰기는 원자 교체라 읽는 쪽이 반쯤 쓴 파일을 보지 않는다.
package enum ReadRetryRequest {
    static let fileName = "read-retry-request"
    static let schema = "cc-lane-read-retry v1"
    /// 판독 상한. 계정 하나가 수십 바이트라 이보다 크면 쓰레기다.
    static let readLimit = 64 * 1024
    /// 요청이 살아 있는 기간(ms). 이만큼 지난 요청은 읽지 않고, 다음에 쓸 때 지운다.
    static let lifetime: Int64 = 24 * 60 * 60 * 1000

    private struct Document: Codable {
        let schema: String
        /// 계정 id 마다 누른 시각(epoch ms).
        let accounts: [String: Int64]
    }

    /// 사용량 디렉터리 아래의 요청 파일.
    static func file(directory: URL) -> URL {
        directory.appendingPathComponent(fileName)
    }

    /// 계정 하나의 요청을 지금 살아 있는 다른 요청에 합쳐 쓴다. 디렉터리가 없으면 만든다. 권한은 600 이다.
    /// 지금 파일을 읽을 수 없으면 빈 것으로 보고 새로 쓴다.
    package static func request(account id: String, at pressed: Date, directory: URL) throws {
        try StoreIO.ensureDirectory(at: directory)
        var accounts = live(directory: directory, now: pressed)
        accounts[id] = loginMilliseconds(pressed)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try StoreIO.writeAtomic(try encoder.encode(Document(schema: schema, accounts: accounts)),
                                to: file(directory: directory), permissions: .ownerReadWrite)
    }

    /// 지금 살아 있는 요청의 누른 시각(epoch ms). 파일이 없거나 깨졌거나 스키마가 다르면 비어 있고,
    /// 지금보다 미래인 값과 하루가 지난 값은 그 항목만 버린다.
    static func live(directory: URL, now: Date) -> [String: Int64] {
        guard case .contents(let data) = BoundedFileRead.read(file(directory: directory), limit: readLimit),
              let document = try? JSONDecoder().decode(Document.self, from: data),
              document.schema == schema else { return [:] }
        let current = loginMilliseconds(now)
        return document.accounts.filter { $0.value <= current && $0.value > current - lifetime }
    }
}
