import Foundation
import Testing
@testable import CCLaneKit

/// 즉시 발행 요청 파일. 쓰고 읽기, 요청마다 새 토큰, 권한, 쓰레기 판독.
@Suite(.offPool) struct PublishRequestTests {
    private let trash = FixtureTrash()

    /// 아직 만들지 않은 사용량 디렉터리.
    private func directory() -> URL {
        trash.track(testTemporaryRoot
            .appendingPathComponent("cc-lane-publish-request-\(UUID().uuidString)", isDirectory: true))
    }

    private func plant(_ text: String, in directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: PublishRequest.file(directory: directory))
    }

    /// 요청은 디렉터리를 만들고 UUID 한 줄을 쓴다. 그 토큰이 그대로 읽힌다.
    @Test func requestWritesATokenThatIsReadBack() throws {
        let directory = directory()
        try PublishRequest.request(directory: directory)
        let token = try #require(PublishRequest.token(directory: directory))
        #expect(UUID(uuidString: token) != nil)
        let text = String(decoding: try Data(contentsOf: PublishRequest.file(directory: directory)), as: UTF8.self)
        #expect(text == token + "\n")
    }

    @Test func eachRequestWritesADifferentToken() throws {
        let directory = directory()
        try PublishRequest.request(directory: directory)
        let first = try #require(PublishRequest.token(directory: directory))
        try PublishRequest.request(directory: directory)
        let second = try #require(PublishRequest.token(directory: directory))
        #expect(first != second)
    }

    @Test func requestFileIsOwnerReadWriteOnly() throws {
        let directory = directory()
        try PublishRequest.request(directory: directory)
        let attributes = try FileManager.default.attributesOfItem(atPath: PublishRequest.file(directory: directory).path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }

    /// 요청은 요청 파일 하나만 남긴다 — 사용량 파일은 발행기의 몫이다.
    @Test func requestLeavesOnlyTheRequestFile() throws {
        let directory = directory()
        try PublishRequest.request(directory: directory)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == [PublishRequest.fileName])
    }

    @Test func missingFileHasNoToken() {
        #expect(PublishRequest.token(directory: directory()) == nil)
    }

    @Test(arguments: [
        "",
        "not a uuid\n",
        "6F9619FF-8B86-D011-B42D-00C04FC964FF\n6F9619FF-8B86-D011-B42D-00C04FC964FE\n",
        "6F9619FF-8B86-D011-B42D-00C04FC964FF junk\n",
        String(repeating: "x", count: 8 * 1024),
    ])
    func malformedContentHasNoToken(_ text: String) throws {
        let directory = directory()
        try plant(text, in: directory)
        #expect(PublishRequest.token(directory: directory) == nil)
    }

    @Test func surroundingWhitespaceIsTrimmed() throws {
        let directory = directory()
        try plant("  6F9619FF-8B86-D011-B42D-00C04FC964FF \n", in: directory)
        #expect(PublishRequest.token(directory: directory) == "6F9619FF-8B86-D011-B42D-00C04FC964FF")
    }
}
