import Testing
import Foundation
@testable import CCLaneKit

/// 차용 기록의 판독·쓰기. 기록은 임시 디렉터리 아래의 파일이고 경로는 주입한다.
@Suite struct BorrowRecordTests {
    private let trash = FixtureTrash()

    private func directory() throws -> URL {
        let root = testTemporaryRoot
            .appendingPathComponent("cc-lane-borrow-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        trash.track(root)
        return root
    }

    private func store() throws -> (BorrowRecordFile, URL) {
        let dir = try directory()
        return (BorrowRecordFile(url: dir.appendingPathComponent("borrow.json")), dir)
    }

    static func record(_ phase: BorrowPhase) -> BorrowRecord {
        BorrowRecord(
            phase: phase, laneConfigDir: "/fixture/.claude-cc",
            donor: BorrowRecordDonor(id: "u3", configDir: "/fixture/.claude-u3", group: [
                BorrowGroupMember(id: "u3", configDir: "/fixture/.claude-u3"),
                BorrowGroupMember(id: "u4", configDir: "/fixture/.claude-u4/"),
            ]),
            triggerWindow: .fiveHour,
            homeWindows: BorrowHomeWindows(
                fiveHour: BorrowWindowReading(utilizationBP: 9_800, resetsAtEpoch: 1_790_420_000),
                sevenDay: .unknown),
            home: "work", sinceEpoch: 1_790_416_800, nonce: "7f3c9a1e5b2d4c6f8091a2b3c4d5e6f7",
            writtenAtEpoch: 1_790_416_801, notBeforeEpoch: 1_790_416_861, attempt: 2)
    }

    // MARK: - 왕복

    @Test func everyPhaseRoundTripsThroughTheFile() throws {
        let (file, _) = try store()
        #expect(BorrowPhase.allPhases.count == 13)
        for phase in BorrowPhase.allPhases {
            let record = Self.record(phase)
            try file.write(record)
            #expect(file.read() == .valid(record), "\(phase.stageName)")
        }
    }

    @Test func revertedRecordKeepsOnlyTheLaneAndNonce() throws {
        let (file, _) = try store()
        let reverted = Self.record(.intent(.admit)).revertedToNone(at: 1_790_416_900)
        try file.write(reverted)
        #expect(file.read() == .valid(reverted))
        #expect(reverted.phase == .none)
        #expect(reverted.donor == nil && reverted.triggerWindow == nil && reverted.home == nil)
        #expect(reverted.laneConfigDir == "/fixture/.claude-cc")
        #expect(reverted.nonce == "7f3c9a1e5b2d4c6f8091a2b3c4d5e6f7")
        #expect(reverted.writtenAtEpoch == 1_790_416_900)
    }

    /// 디스크의 공개 두 키와 새 키의 철자. 라우터는 `state` 와 `donor` 만 읽는다.
    @Test func encodedRecordCarriesStateStageAndGroup() throws {
        let data = BorrowRecordCodec.encode(Self.record(.borrowed(.settle)))
        guard case .object(let object) = try CanonJSON.parse(data) else { Issue.record("객체여야 한다"); return }
        #expect(object.keys == ["schema", "state", "lane_config_dir", "donor", "trigger_window", "home_windows",
                                "since_epoch", "nonce", "written_at_epoch", "home", "stage", "not_before_epoch",
                                "attempt"])
        #expect(object.get("state") == .present(.mint("borrowed")))
        #expect(object.get("stage") == .present(.mint("borrowed/settle")))
        guard case .present(.object(let donor)) = object.get("donor") else { Issue.record("기증자가 객체여야 한다"); return }
        #expect(donor.keys == ["id", "config_dir", "group"])
    }

    @Test func unknownKeysAreIgnored() throws {
        let (file, _) = try store()
        let record = Self.record(.returning(.publish))
        guard case .object(var object) = try CanonJSON.parse(BorrowRecordCodec.encode(record)) else {
            Issue.record("객체여야 한다"); return
        }
        object.set("future_field", .mint("x"))
        try StoreIO.writeAtomic(CanonJSON.encodeToData(.object(object), .pretty), to: file.url)
        #expect(file.read() == .valid(record))
    }

    // MARK: - 쓰기

    @Test func writeLeavesOwnerOnlyFileAndNoTemporary() throws {
        let (file, dir) = try store()
        try file.write(Self.record(.intent(.admit)))
        try file.write(Self.record(.intent(.park)))
        let attributes = try FileManager.default.attributesOfItem(atPath: file.url.path)
        #expect(try #require(attributes[.posixPermissions] as? NSNumber).intValue == 0o600)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["borrow.json"])
        #expect(file.read() == .valid(Self.record(.intent(.park))))
    }

    @Test func writeIntoMissingDirectoryThrowsAndLeavesNothing() throws {
        let dir = try directory()
        let file = BorrowRecordFile(url: dir.appendingPathComponent("missing").appendingPathComponent("borrow.json"))
        #expect(throws: (any Error).self) { try file.write(Self.record(.intent(.admit))) }
        #expect(file.read() == .absent)
    }

    // MARK: - 세 판독

    @Test func absentFileReadsAbsent() throws {
        let (file, _) = try store()
        #expect(file.read() == .absent)
    }

    /// 손상은 어떤 경우에도 `none` 이 아니다.
    @Test func damagedRecordsReadCorrupt() throws {
        let (file, _) = try store()
        let valid = BorrowRecordCodec.encode(Self.record(.borrowed(.steady)))
        let text = String(decoding: valid, as: UTF8.self)
        let cases: [(String, Data)] = [
            ("잘린 바이트", valid.prefix(valid.count / 2)),
            ("빈 파일", Data()),
            ("JSON 아님", Data("not json".utf8)),
            ("배열", Data("[]".utf8)),
            ("모르는 스키마", Data(text.replacingOccurrences(of: "cc-lane-borrow v1", with: "cc-lane-borrow v2").utf8)),
            ("열거 밖 상태", Data(text.replacingOccurrences(of: "\"borrowed\"", with: "\"lent\"").utf8)),
            ("상태와 단계 어긋남", Data(text.replacingOccurrences(of: "\"borrowed/steady\"", with: "\"intent/admit\"").utf8)),
            ("열거 밖 트리거", Data(text.replacingOccurrences(of: "\"five_hour\",", with: "\"daily\",").utf8)),
            ("숫자 자리에 문자열", Data(text.replacingOccurrences(of: "\"attempt\": 2", with: "\"attempt\": \"2\"").utf8)),
        ]
        for (why, data) in cases {
            try StoreIO.writeAtomic(data, to: file.url)
            #expect(file.read() == .corrupt, "\(why)")
        }
    }

    @Test func missingRequiredKeyReadsCorrupt() throws {
        let (file, _) = try store()
        let record = Self.record(.intent(.inject))
        for key in ["schema", "state", "stage", "lane_config_dir", "donor", "trigger_window", "home_windows",
                    "since_epoch", "nonce", "written_at_epoch", "home", "not_before_epoch", "attempt"] {
            guard case .object(var object) = try CanonJSON.parse(BorrowRecordCodec.encode(record)) else {
                Issue.record("객체여야 한다"); return
            }
            object.remove(key)
            try StoreIO.writeAtomic(CanonJSON.encodeToData(.object(object), .pretty), to: file.url)
            #expect(file.read() == .corrupt, "\(key)")
        }
    }

    @Test func oversizeAndUnreadableReadCorrupt() throws {
        let (file, dir) = try store()
        try StoreIO.writeAtomic(Data(repeating: 0x20, count: BorrowRecordFile.readLimit + 1), to: file.url)
        #expect(file.read() == .corrupt)
        // 이름 자리에 디렉터리가 있으면 열 수는 있어도 읽지 못한다 — 부재가 아니다.
        let blocked = BorrowRecordFile(url: dir.appendingPathComponent("blocked"))
        try FileManager.default.createDirectory(at: blocked.url, withIntermediateDirectories: true)
        #expect(blocked.read() == .corrupt)
    }
}

/// 공유 차용의 두 단계와 `share` 키.
@Suite(.offPool) struct BorrowRecordShareTests {
    private let trash = FixtureTrash()

    private func store() throws -> BorrowRecordFile {
        let root = testTemporaryRoot
            .appendingPathComponent("cc-lane-borrow-share-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        trash.track(root)
        return BorrowRecordFile(url: root.appendingPathComponent("borrow.json"))
    }

    private static func shared(_ phase: BorrowPhase) -> BorrowRecord {
        var record = BorrowRecordTests.record(phase)
        record.share = true
        return record
    }

    /// 라우터가 읽는 `state` 는 두 단계 모두 `borrowed` 다.
    @Test func sharedAndConvertRoundTripWithTheShareKey() throws {
        let file = try store()
        for phase in [BorrowPhase.borrowed(.shared), .borrowed(.convert)] {
            let record = Self.shared(phase)
            try file.write(record)
            #expect(file.read() == .valid(record), "\(phase.stageName)")
            guard case .object(let object) = try CanonJSON.parse(BorrowRecordCodec.encode(record)) else {
                Issue.record("객체여야 한다"); return
            }
            #expect(object.get("state") == .present(.mint("borrowed")))
            #expect(object.get("stage") == .present(.mint(phase.stageName)))
            #expect(object.get("share") == .present(.bool(true)))
        }
        #expect(BorrowPhase.borrowed(.shared).stageName == "borrowed/shared")
        #expect(BorrowPhase.borrowed(.convert).stageName == "borrowed/convert")
    }

    /// 거짓은 싣지 않고, 없는 키는 거짓으로 읽는다.
    @Test func falseShareIsOmittedAndAbsentReadsFalse() throws {
        let file = try store()
        let record = BorrowRecordTests.record(.borrowed(.settle))
        guard case .object(let object) = try CanonJSON.parse(BorrowRecordCodec.encode(record)) else {
            Issue.record("객체여야 한다"); return
        }
        #expect(object.get("share") == .absent)
        try file.write(record)
        guard case .valid(let read) = file.read() else { Issue.record("유효해야 한다"); return }
        #expect(!read.share)
    }

    /// 있는데 불리언이 아니면 손상이다.
    @Test func nonBooleanShareReadsCorrupt() throws {
        let file = try store()
        for value: JSONValue in [.mint("true"), .mint(Int64(1)), .null] {
            guard case .object(var object) = try CanonJSON.parse(
                BorrowRecordCodec.encode(Self.shared(.borrowed(.shared)))) else {
                Issue.record("객체여야 한다"); return
            }
            object.set("share", value)
            try StoreIO.writeAtomic(CanonJSON.encodeToData(.object(object), .pretty), to: file.url)
            #expect(file.read() == .corrupt, "\(value)")
        }
    }

    /// 철회는 `share` 를 지운다.
    @Test func revertDropsShare() {
        let reverted = Self.shared(.intent(.admit)).revertedToNone(at: 1_790_416_900)
        #expect(!reverted.share)
        #expect(!String(decoding: BorrowRecordCodec.encode(reverted), as: UTF8.self).contains("\"share\""))
    }
}

/// 홈이 5시간 한도 없음이었음을 남기는 선택 키 `home_five_hour_unlimited`.
@Suite(.offPool) struct BorrowRecordHomeUnlimitedTests {
    private let trash = FixtureTrash()

    private func store() throws -> BorrowRecordFile {
        let root = testTemporaryRoot
            .appendingPathComponent("cc-lane-borrow-home-unlimited-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        trash.track(root)
        return BorrowRecordFile(url: root.appendingPathComponent("borrow.json"))
    }

    private static func unlimited(_ phase: BorrowPhase) -> BorrowRecord {
        var record = BorrowRecordTests.record(phase)
        record.homeFiveHourUnlimited = true
        return record
    }

    @Test func trueRoundTripsWithTheKey() throws {
        let file = try store()
        let record = Self.unlimited(.borrowed(.steady))
        try file.write(record)
        #expect(file.read() == .valid(record))
        guard case .object(let object) = try CanonJSON.parse(BorrowRecordCodec.encode(record)) else {
            Issue.record("객체여야 한다"); return
        }
        #expect(object.get("home_five_hour_unlimited") == .present(.bool(true)))
    }

    /// 거짓은 싣지 않아 기존 기록의 바이트가 그대로이고, 없는 키는 거짓으로 읽는다.
    @Test func falseIsOmittedAndAbsentReadsFalse() throws {
        let file = try store()
        let record = BorrowRecordTests.record(.borrowed(.steady))
        #expect(!String(decoding: BorrowRecordCodec.encode(record), as: UTF8.self)
            .contains("\"home_five_hour_unlimited\""))
        try file.write(record)
        guard case .valid(let read) = file.read() else { Issue.record("유효해야 한다"); return }
        #expect(!read.homeFiveHourUnlimited)
    }

    /// 있는데 불리언이 아니면 손상이다.
    @Test func nonBooleanReadsCorrupt() throws {
        let file = try store()
        for value: JSONValue in [.mint("true"), .mint(Int64(1)), .null] {
            guard case .object(var object) = try CanonJSON.parse(
                BorrowRecordCodec.encode(Self.unlimited(.borrowed(.steady)))) else {
                Issue.record("객체여야 한다"); return
            }
            object.set("home_five_hour_unlimited", value)
            try StoreIO.writeAtomic(CanonJSON.encodeToData(.object(object), .pretty), to: file.url)
            #expect(file.read() == .corrupt, "\(value)")
        }
    }

    /// 철회는 이 값을 지운다.
    @Test func revertDropsTheValue() {
        let reverted = Self.unlimited(.intent(.admit)).revertedToNone(at: 1_790_416_900)
        #expect(!reverted.homeFiveHourUnlimited)
    }
}
