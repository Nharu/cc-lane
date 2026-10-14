import Testing
import Foundation
import Darwin
@testable import CCLaneKit

/// 리셋권 기록 저장소. 기록 파일과 락이 전부 임시 디렉터리 아래에 있다.
@Suite struct ResetPassStoreTests {
    private let trash = FixtureTrash()
    private static let now: Int64 = 1_800_000_000
    private static let day: Int64 = 86_400

    private func directory() throws -> URL {
        let root = testTemporaryRoot.appendingPathComponent("cc-lane-reset-pass-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        trash.track(root)
        return root
    }

    /// id 를 차례로 내주는 생성기.
    private final class IDSequence: @unchecked Sendable {
        private let lock = NSLock()
        private var ids: [String]
        init(_ ids: [String]) { self.ids = ids }
        func next() -> String {
            lock.lock(); defer { lock.unlock() }
            return ids.isEmpty ? "rp-ffffffff" : ids.removeFirst()
        }
    }

    private func store(_ directory: URL, ids: [String] = [], lockBudget: Duration = .seconds(5)) -> ResetPassStore {
        let sequence = IDSequence(ids)
        return ResetPassStore(file: directory.appendingPathComponent(ResetPassRecord.fileName), lockBudget: lockBudget,
                              makeID: { sequence.next() })
    }

    private func text(_ store: ResetPassStore) throws -> String {
        String(decoding: try #require(try StoreIO.readData(at: store.file)), as: UTF8.self)
    }

    private func record(_ store: ResetPassStore) throws -> ResetPassRecord {
        guard case .present(let record) = store.read() else {
            Issue.record("기록을 읽지 못했다"); return ResetPassRecord(passes: [])
        }
        return record
    }

    // MARK: - 판독

    @Test func absentFileReadsAbsent() throws {
        #expect(store(try directory()).read() == .absent)
    }

    @Test func corruptFileReadsUnreadableAndRefusesMutation() throws {
        let store = store(try directory(), ids: ["rp-00000001"])
        try Data("{ not json".utf8).write(to: store.file)
        guard case .unreadable = store.read() else { Issue.record("판독 실패가 아니다"); return }
        #expect(throws: ResetPassError.self) {
            try store.add(account: "work", kind: .unknown, expiresAtEpoch: Self.now + Self.day, note: nil, now: Self.now)
        }
        #expect(try text(store) == "{ not json")
    }

    @Test func invalidDocumentReadsUnreadable() throws {
        let store = store(try directory())
        try Data("{\"schema\": \"cc-lane-reset-passes v1\", \"passes\": [{\"id\": \"bad\"}]}".utf8).write(to: store.file)
        guard case .unreadable = store.read() else { Issue.record("판독 실패가 아니다"); return }
    }

    // MARK: - 추가와 원자적 기록

    @Test func addWritesCanonicalDocumentWithMode600() throws {
        let directory = try directory()
        let store = store(directory, ids: ["rp-0000000a"])
        let pass = try store.add(account: "work", kind: .unknown, expiresAtEpoch: 1_800_043_200, note: nil,
                                 now: 1_799_900_000)
        #expect(pass.id == "rp-0000000a")
        #expect(try text(store) == """
        {
          "schema": "cc-lane-reset-passes v1",
          "passes": [
            {
              "id": "rp-0000000a",
              "account": "work",
              "kind": "unknown",
              "expires_at_epoch": 1800043200,
              "added_at_epoch": 1799900000,
              "used_at_epoch": null,
              "note": null
            }
          ]
        }

        """)
        let entries = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(entries.sorted() == [".reset-passes.json.lock", "reset-passes.json"])
        let attributes = try FileManager.default.attributesOfItem(atPath: store.file.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }

    @Test func addSkipsCollidingIDs() throws {
        let store = store(try directory(), ids: ["rp-00000001", "rp-00000001", "rp-00000002"])
        try store.add(account: "work", kind: .sevenDay, expiresAtEpoch: Self.now + Self.day, note: nil, now: Self.now)
        let second = try store.add(account: "work", kind: .sevenDay, expiresAtEpoch: Self.now + Self.day, note: "메모",
                                   now: Self.now)
        #expect(second.id == "rp-00000002")
        #expect(try record(store).passes.map(\.id) == ["rp-00000001", "rp-00000002"])
        #expect(try record(store).passes.last?.note == "메모")
    }

    @Test func overlongNoteIsNotWritten() throws {
        let store = store(try directory(), ids: ["rp-00000001"])
        #expect(throws: ResetPassError.wouldViolate([ResetPassViolation(reason: "note-too-long", pass: "rp-00000001")])) {
            try store.add(account: "work", kind: .unknown, expiresAtEpoch: Self.now + Self.day,
                          note: String(repeating: "x", count: 201), now: Self.now)
        }
        #expect(store.read() == .absent)
    }

    // MARK: - 사용 표시

    private func seeded() throws -> ResetPassStore {
        let store = store(try directory(), ids: ["rp-00000001", "rp-00000002", "rp-00000003", "rp-00000004"])
        try store.add(account: "work", kind: .sevenDay, expiresAtEpoch: Self.now + 5 * Self.day, note: nil, now: Self.now)
        try store.add(account: "work", kind: .fiveHour, expiresAtEpoch: Self.now + 3 * Self.day, note: nil, now: Self.now)
        try store.add(account: "work", kind: .sevenDay, expiresAtEpoch: Self.now + 4 * Self.day, note: nil, now: Self.now)
        try store.add(account: "busy", kind: .sevenDay, expiresAtEpoch: Self.now + 1 * Self.day, note: nil, now: Self.now)
        return store
    }

    @Test func useMarksTheEarliestHeldPass() throws {
        let store = try seeded()
        let used = try store.use(account: "work", passID: nil, kind: nil, now: Self.now + 10)
        #expect(used.id == "rp-00000002")
        #expect(used.usedAtEpoch == Self.now + 10)
        #expect(try record(store).passes.first { $0.id == "rp-00000002" }?.usedAtEpoch == Self.now + 10)
    }

    @Test func useNarrowsByKind() throws {
        let store = try seeded()
        #expect(try store.use(account: "work", passID: nil, kind: .sevenDay, now: Self.now).id == "rp-00000003")
        #expect(try store.use(account: "work", passID: nil, kind: .sevenDay, now: Self.now).id == "rp-00000001")
        #expect(throws: ResetPassError.noHeldPass(account: "work", kind: "seven_day")) {
            try store.use(account: "work", passID: nil, kind: .sevenDay, now: Self.now)
        }
    }

    @Test func useByIDChecksOwnershipAndState() throws {
        let store = try seeded()
        #expect(try store.use(account: "work", passID: "rp-00000001", kind: nil, now: Self.now).id == "rp-00000001")
        #expect(throws: ResetPassError.passNotHeld("rp-00000001")) {
            try store.use(account: "work", passID: "rp-00000001", kind: nil, now: Self.now)
        }
        #expect(throws: ResetPassError.passAccountMismatch(pass: "rp-00000004", account: "work")) {
            try store.use(account: "work", passID: "rp-00000004", kind: nil, now: Self.now)
        }
        #expect(throws: ResetPassError.unknownPass("rp-0000ffff")) {
            try store.use(account: "work", passID: "rp-0000ffff", kind: nil, now: Self.now)
        }
        #expect(throws: ResetPassError.noHeldPass(account: "nobody", kind: nil)) {
            try store.use(account: "nobody", passID: nil, kind: nil, now: Self.now)
        }
    }

    @Test func expiredPassIsNotChosen() throws {
        let store = try seeded()
        #expect(try store.use(account: "work", passID: nil, kind: nil, now: Self.now + 3 * Self.day).id == "rp-00000003")
    }

    @Test func setKindAndRemove() throws {
        let store = try seeded()
        #expect(try store.setKind(passID: "rp-00000002", kind: .unknown, now: Self.now).kind == .unknown)
        #expect(try record(store).passes.first { $0.id == "rp-00000002" }?.kind == .unknown)
        #expect(try store.remove(passID: "rp-00000002", now: Self.now).id == "rp-00000002")
        #expect(try record(store).passes.map(\.id) == ["rp-00000001", "rp-00000003", "rp-00000004"])
        #expect(throws: ResetPassError.unknownPass("rp-00000002")) {
            try store.remove(passID: "rp-00000002", now: Self.now)
        }
    }

    // MARK: - 앱-4: 모르는 값의 보존

    /// 손으로 넣은 종류(`both`·`bogus`)와 모르는 필드가 다른 리셋권의 `use`·`set-kind` 뒤에도 바이트
    /// 그대로 남는다. 원본을 정준 모양으로 써 두고, 바뀐 두 줄만 다른 기대 바이트와 비교한다.
    @Test func unknownKindsAndFieldsSurviveOtherWrites() throws {
        let store = store(try directory())
        let canonical = """
        {
          "schema": "cc-lane-reset-passes v1",
          "generator": {
            "name": "future",
            "rev": 9
          },
          "passes": [
            {
              "id": "rp-0000000a",
              "account": "work",
              "kind": "unknown",
              "expires_at_epoch": 1800043200,
              "added_at_epoch": 1799900000,
              "used_at_epoch": null,
              "note": null
            },
            {
              "id": "rp-0000000b",
              "account": "work",
              "kind": "both",
              "expires_at_epoch": 1802592000,
              "added_at_epoch": 1799900000,
              "used_at_epoch": null,
              "note": "손으로 넣음",
              "future_field": [
                1.50,
                "x"
              ]
            },
            {
              "id": "rp-0000000c",
              "account": "busy",
              "kind": "bogus",
              "expires_at_epoch": 1801209600,
              "added_at_epoch": 1799900000,
              "used_at_epoch": null,
              "note": null
            }
          ]
        }

        """
        try Data(canonical.utf8).write(to: store.file)
        guard case .present = store.read() else { Issue.record("원본이 검사를 통과하지 못했다"); return }

        try store.use(account: "work", passID: "rp-0000000a", kind: nil, now: Self.now)
        try store.setKind(passID: "rp-0000000a", kind: .sevenDay, now: Self.now)

        let expected = canonical
            .replacingOccurrences(of: "\"kind\": \"unknown\"", with: "\"kind\": \"seven_day\"")
            .replacingOccurrences(of: "\"used_at_epoch\": null,\n      \"note\": null\n    },\n    {\n      \"id\": \"rp-0000000b\"",
                                  with: "\"used_at_epoch\": 1800000000,\n      \"note\": null\n    },\n    {\n      \"id\": \"rp-0000000b\"")
        #expect(expected != canonical)
        #expect(try text(store) == expected)
        let passes = try record(store).passes
        #expect(passes.map(\.kind) == [.sevenDay, .both, .other("bogus")])
    }

    /// 입력에서 빠진 종류도 기록에서는 다섯 경우가 모두 읽히고, 다른 리셋권을 쓴 뒤에도 같은 문자열로 남는다.
    @Test func everyRecordedKindReadsAndRewrites() throws {
        let store = store(try directory())
        let raws = ["five_hour", "seven_day", "unknown", "both", "bogus"]
        let passes = raws.enumerated().map { index, raw in
            """
                {
                  "id": "rp-0000000\(index + 1)",
                  "account": "work",
                  "kind": "\(raw)",
                  "expires_at_epoch": \(Self.now + Self.day * Int64(index + 1)),
                  "added_at_epoch": 1799900000,
                  "used_at_epoch": null,
                  "note": null
                }
            """
        }
        try Data("""
        {
          "schema": "cc-lane-reset-passes v1",
          "passes": [
        \(passes.joined(separator: ",\n"))
          ]
        }

        """.utf8).write(to: store.file)
        #expect(try record(store).passes.map(\.kind) == [.fiveHour, .sevenDay, .unknown, .both, .other("bogus")])

        try store.use(account: "work", passID: "rp-00000001", kind: nil, now: Self.now)

        #expect(try record(store).passes.map(\.kind.rawValue) == raws)
        let written = try text(store)
        for raw in raws { #expect(written.contains("\"kind\": \"\(raw)\""), "\(raw)") }
    }

    // MARK: - 90일 정리

    @Test func pruneDropsPassesEndedNinetyDaysAgoOnNextWrite() throws {
        let store = store(try directory(), ids: ["rp-00000001", "rp-00000002", "rp-00000003", "rp-00000004",
                                                  "rp-00000005"])
        let start: Int64 = 1_700_000_000
        try store.add(account: "work", kind: .sevenDay, expiresAtEpoch: start + 10, note: nil, now: start)   // 만료
        try store.add(account: "work", kind: .sevenDay, expiresAtEpoch: start + 1000 * Self.day, note: nil, now: start)
        try store.use(account: "work", passID: "rp-00000002", kind: nil, now: start + 20)                     // 사용
        try store.add(account: "work", kind: .sevenDay, expiresAtEpoch: start + 1000 * Self.day, note: nil,
                      now: start + 30)                                                                         // 보유
        let edge = start + 10 + ResetPassStore.retentionSeconds
        try store.add(account: "busy", kind: .unknown, expiresAtEpoch: edge + 1000, note: nil, now: edge - 1)
        #expect(try record(store).passes.map(\.id) == ["rp-00000001", "rp-00000002", "rp-00000003", "rp-00000004"])
        try store.add(account: "busy", kind: .unknown, expiresAtEpoch: edge + 1000, note: nil, now: edge)
        #expect(try record(store).passes.map(\.id) == ["rp-00000002", "rp-00000003", "rp-00000004", "rp-00000005"])
        try store.remove(passID: "rp-00000005", now: start + 20 + ResetPassStore.retentionSeconds)
        #expect(try record(store).passes.map(\.id) == ["rp-00000003", "rp-00000004"])
    }

    // MARK: - 락

    @Test func lockTimeoutLeavesFileUntouched() throws {
        let store = store(try directory(), ids: ["rp-00000001", "rp-00000002"], lockBudget: .milliseconds(100))
        try store.add(account: "work", kind: .unknown, expiresAtEpoch: Self.now + Self.day, note: nil, now: Self.now)
        let before = try text(store)
        let fd = Darwin.open(store.lockFile.path, O_RDWR | O_CLOEXEC)
        #expect(fd >= 0)
        defer { close(fd) }
        #expect(flock(fd, LOCK_EX | LOCK_NB) == 0)
        #expect(throws: ResetPassError.lockTimedOut(path: store.lockFile.path)) {
            try store.add(account: "work", kind: .unknown, expiresAtEpoch: Self.now + Self.day, note: nil, now: Self.now)
        }
        _ = flock(fd, LOCK_UN)
        #expect(try text(store) == before)
    }

    @Test func defaultLockBudgetIsFiveSeconds() {
        #expect(ResetPassStore(file: URL(fileURLWithPath: "/nonexistent/reset-passes.json")).lockBudget == .seconds(5))
    }
}
