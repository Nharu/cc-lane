import Foundation

/// `accounts/<slug>.keys.json` 과 `pool.json` 의 읽기·쓰기.
///
/// **경로는 `EngineEnv` 를 통해서만 얻고 `KeychainStore` 는 인자로도 받지 않는다.** 후자가
/// 이 타입의 요점이다 — 읽기 전용 캡처가 라이브 keychain 슬롯을 만들 수 없다는 것이 리뷰가
/// 지키는 규율이 아니라 서명이 지키는 구조적 사실이 된다. 시크릿을 옮기는 경로는 별도의
/// 타입이 소유하며 그 타입만이 어댑터를 받는다.
struct AccountSnapshotStore: Sendable {
    let layout: VaultLayout

    init(layout: VaultLayout) {
        self.layout = layout
    }

    func snapshotExists(slug: String) -> Bool {
        FileManager.default.fileExists(atPath: layout.snapshotFile(slug: slug).path)
    }

    func load(slug: String) throws(VaultError) -> AccountSnapshot {
        let url = layout.snapshotFile(slug: slug)
        let data = try VaultFileIO.read(url)
        do {
            return try AccountSnapshot.decode(data)
        } catch {
            throw .snapshotDecodeFailed(path: url.path, reason: error)
        }
    }

    func save(_ snapshot: AccountSnapshot, slug: String) throws(VaultError) {
        try VaultFileIO.writeAtomically(snapshot.encoded(), to: layout.snapshotFile(slug: slug))
    }

    /// 문서에서 17키를 캡처해 슬롯 파일에 파킹한다. 이 경로 전체가 keychain 을 만지지 않는다.
    @discardableResult
    func captureAndSave(from document: JSONObject, slug: String) throws(VaultError)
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
