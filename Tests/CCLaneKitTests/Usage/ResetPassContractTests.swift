import CryptoKit
import Testing
import Foundation
@testable import CCLaneKit

/// 리셋권 공개의 계약 고정 입력. 라우터 쪽 레포에도 사본이 있고, 두 레포의 시험이 각자 SHA-256 리터럴을
/// 고정한다. 바이트는 이 발행기가 동반 입력(`reset-passes.record.json`)과 트래커 행에서 낸
/// 정규 예쁜 형식이다.
@Suite struct ResetPassContractTests {
    private let trash = FixtureTrash()

    private static let directory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/UsageContract", isDirectory: true)

    /// 고정 입력 파일 바이트의 SHA-256. 계정마다 `five_hour_limit` 를 실은 바이트의 해시다. 라우터 쪽 사본과
    /// 그 시험의 리터럴은 라우터가 그 키를 읽게 바뀔 때 이 바이트로 함께 맞춘다 — 그때까지 두 레포의 값이 다르다.
    static let contractSHA256 = "cf1241826575fe3ac7d6620dcadfa72335d3f8733470b02f8ce3b91919a46457"

    /// 고정 입력이 싣는 조직 해시 자리 값. 실제 해시는 합성 조직 uuid 에서 나오므로 비교 전에 바꾼다.
    private static let orgHashPlaceholders = [
        "work": "1111111111111111", "busy": "2222222222222222",
        "late": "3333333333333333", "full": "4444444444444444",
    ]

    private static func fixture(_ name: String) throws -> Data {
        try Data(contentsOf: directory.appendingPathComponent(name))
    }

    @Test func contractBytesMatchThePinnedDigest() throws {
        let bytes = try Self.fixture("usage-reset-passes.json")
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        #expect(digest == Self.contractSHA256)
    }

    @Test func companionRecordIsAValidRecord() throws {
        let root = try CanonJSON.parse(try Self.fixture("reset-passes.record.json"))
        #expect(ResetPassValidator.violations(of: root).isEmpty)
    }

    @Test func publisherOutputEqualsTheContractFixture() throws {
        let fixture = try UsageFixture(trash: trash)
        try fixture.writeContractInputs()
        try Self.fixture("reset-passes.record.json").write(to: fixture.environment.resetPassFile)
        let report = try fixture.publisher().publishOnce(now: UsageFixture.now)
        #expect(report.resetPassStatus == .read)
        #expect(report.accountCount == 5)
        #expect(report.observedAccountCount == 4)

        let bytes = try #require(try fixture.usageBytes())
        guard case .object(let envelope) = try CanonJSON.parse(bytes),
              case .present(.array(let accounts)) = envelope.get("accounts")
        else { Issue.record("봉투 모양이 다르다"); return }
        var text = String(decoding: bytes, as: UTF8.self)
        for case .object(let account) in accounts {
            guard case .present(.string(let id)) = account.get("id"),
                  case .present(.string(let configDir)) = account.get("config_dir")
            else { Issue.record("계정 모양이 다르다"); return }
            text = text.replacingOccurrences(of: "\"config_dir\": \"\(configDir.value)\"",
                                             with: "\"config_dir\": \"/fixture/\(id.value)\"")
            if case .present(.string(let hash)) = account.get("org_hash"),
               let placeholder = Self.orgHashPlaceholders[id.value] {
                text = text.replacingOccurrences(of: "\"org_hash\": \"\(hash.value)\"",
                                                 with: "\"org_hash\": \"\(placeholder)\"")
            }
        }
        #expect(text == String(decoding: try Self.fixture("usage-reset-passes.json"), as: UTF8.self))
    }
}
