import Foundation

/// `accounts/<slug>.keys.json` 과 `pool.json` 의 읽기·쓰기.
///
/// **경로는 `EngineEnv` 를 통해서만 얻고, 시크릿 store 를 추상한 프로토콜은 인자로도 받지
/// 않는다.** 후자가 이 타입의 요점이다 — 읽기 전용 캡처가 라이브 keychain 슬롯을 만들 수 없다는
/// 것이 리뷰가 지키는 규율이 아니라 서명이 지키는 구조적 사실이 된다. 시크릿을 옮기는 경로는
/// 별도의 타입이 소유하며 그 타입만이 어댑터를 받는다.
///
/// 그 프로토콜 이름을 이 파일에 문면으로 적지 않는다 — 이 성질을 지키는 소스 레벨 게이트가 이
/// 디렉터리를 훑으며 그 이름의 부재를 단언하므로, 주석이 그 이름을 담으면 게이트가 주석에 걸린다.
/// 같은 트리의 레거시 키 게이트가 이미 같은 이유로 같은 형태를 쓴다.
struct AccountSnapshotStore: Sendable {
    let layout: VaultLayout

    init(layout: VaultLayout) {
        self.layout = layout
    }

    func snapshotExists(slug: AccountSlug) -> Bool {
        FileManager.default.fileExists(atPath: layout.snapshotFile(slug: slug).path)
    }

    func load(slug: AccountSlug) throws(VaultError) -> AccountSnapshot {
        let url = layout.snapshotFile(slug: slug)
        let data = try VaultFileIO.read(url)
        do {
            return try AccountSnapshot.decode(data)
        } catch {
            throw .snapshotDecodeFailed(path: url.path, reason: error)
        }
    }

    /// 계정 사본 디렉터리의 `*.keys.json` 전부. 디렉터리 목록을 못 읽으면 던지고, 사본 하나를 읽거나 풀지 못하면
    /// 그 하나만 건너뛴다. 순서는 파일 이름 순이다.
    func listSnapshots() throws(VaultError) -> [AccountSnapshot] {
        let directory = layout.accountsDir
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        } catch {
            throw .fileReadFailed(path: directory.path, message: String(describing: error))
        }
        return names.filter { $0.hasSuffix(".keys.json") }.sorted().compactMap { name in
            guard let data = try? VaultFileIO.read(directory.appendingPathComponent(name)) else { return nil }
            return try? AccountSnapshot.decode(data)
        }
    }

    func save(_ snapshot: AccountSnapshot, slug: AccountSlug) throws(VaultError) {
        try VaultFileIO.writeAtomically(snapshot.encoded(), to: layout.snapshotFile(slug: slug))
    }

    /// 문서에서 17키를 캡처해 슬롯 파일에 파킹한다. 이 경로 전체가 keychain 을 만지지 않는다.
    @discardableResult
    func captureAndSave(from document: JSONObject, slug: AccountSlug) throws(VaultError)
        -> AccountSnapshot
    {
        let snapshot = AccountSnapshot.capture(from: document)
        try save(snapshot, slug: slug)
        return snapshot
    }

    func loadPool() throws(VaultError) -> PoolFile {
        let url = layout.poolFile
        let data = try VaultFileIO.read(url)
        do {
            return try PoolFile.decode(data)
        } catch {
            throw .poolDecodeFailed(path: url.path, reason: error)
        }
    }

    func savePool(_ pool: PoolFile) throws(VaultError) {
        try VaultFileIO.writeAtomically(pool.encoded(), to: layout.poolFile)
    }
}
