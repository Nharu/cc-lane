import CryptoKit
import Foundation
import Testing
@testable import CCLaneKit

/// 운용 단계 기록의 두 레포 계약. 같은 바이트의 파일이 라우터 쪽 레포에도 있고, 두 레포의 시험이 같은 SHA-256
/// 리터럴을 고정한다. `phase-burst.json` 은 쓰는 쪽이 내는 정확한 바이트이고, `phase-reader-cases.jsonl` 은 한
/// 줄에 판독 사례 하나다 — 입력 바이트(`null` 은 파일 없음), 지금 시각, 기대 단계·출처·몰아 쓰기 시간·그 출처.
@Suite(.offPool) struct PhaseContractTests {
    private let trash = FixtureTrash()

    private static let directory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/PhaseContract", isDirectory: true)

    /// 두 고정 파일 바이트의 SHA-256. 라우터 쪽 시험과 같은 리터럴이다.
    static let burstSHA256 = "ef7b156975cf5ec88a846b98f05b61b1fa6b506a1e4a6eb1d080ad03a04333d5"
    static let readerCasesSHA256 = "da977d094925ddaa6bc444ebfc9a7c6963ebfa4e7853506922b797a6737338af"

    /// 쓰는 쪽 고정 입력: 이 시각에 `burst --for 8h`, 몰아 쓰기 시간은 기본값.
    private static let burstNow: Int64 = 1_792_168_602

    private struct ReaderCase: Decodable {
        let name: String
        let input: String?
        let now: Int64
        let phase: String
        let source: String
        let burstLengthS: Int64
        let burstLengthSource: String

        enum CodingKeys: String, CodingKey {
            case name, input, now, phase, source
            case burstLengthS = "burst_length_s"
            case burstLengthSource = "burst_length_source"
        }
    }

    private static func fixture(_ name: String) throws -> Data {
        try Data(contentsOf: directory.appendingPathComponent(name))
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func temporaryDirectory() throws -> URL {
        let url = trash.track(testTemporaryRoot.appendingPathComponent("cc-lane-phase-contract-\(UUID().uuidString)"))
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func fixtureBytesMatchThePinnedDigests() throws {
        #expect(Self.sha256(try Self.fixture("phase-burst.json")) == Self.burstSHA256)
        #expect(Self.sha256(try Self.fixture("phase-reader-cases.jsonl")) == Self.readerCasesSHA256)
    }

    @Test func writerBytesEqualTheBurstFixture() throws {
        let store = PhaseStore(file: try temporaryDirectory().appendingPathComponent("phase.json"))
        let core = PhaseCommandCore(store: store, timeZone: TimeZone(identifier: "Asia/Seoul")!, now: Self.burstNow)
        #expect(core.run(["burst", "--for", "8h"]).exit == 0)
        #expect(try Data(contentsOf: store.file) == (try Self.fixture("phase-burst.json")))
    }

    @Test func everyReaderCaseJudgesAsExpected() throws {
        let lines = String(decoding: try Self.fixture("phase-reader-cases.jsonl"), as: UTF8.self)
            .split(separator: "\n")
        #expect(lines.count >= 20)
        let directory = try temporaryDirectory()
        for line in lines {
            let readerCase = try JSONDecoder().decode(ReaderCase.self, from: Data(line.utf8))
            let file = directory.appendingPathComponent("\(readerCase.name)/phase.json")
            if let input = readerCase.input {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true)
                try Data(input.utf8).write(to: file)
            }
            let verdict = OperatingPhaseVerdict.judge(PhaseStore(file: file).read(), now: readerCase.now)
            #expect(verdict.phase.rawValue == readerCase.phase, "\(readerCase.name)")
            #expect(verdict.source.rawValue == readerCase.source, "\(readerCase.name)")
            #expect(verdict.burstLengthSeconds == readerCase.burstLengthS, "\(readerCase.name)")
            #expect(verdict.burstLengthSource.rawValue == readerCase.burstLengthSource, "\(readerCase.name)")
        }
    }
}
