import Testing
import Foundation
@testable import CCLaneKit

/// 리셋권 기록 모델 — 종류 해석, 덮는 창, id·note 검사, 유도 상태.
@Suite struct ResetPassRecordTests {
    @Test func kindParsesContractValuesAndKeepsUnknownStrings() {
        #expect(ResetPassKind(raw: "five_hour") == .fiveHour)
        #expect(ResetPassKind(raw: "seven_day") == .sevenDay)
        #expect(ResetPassKind(raw: "unknown") == .unknown)
        #expect(ResetPassKind(raw: "both") == .both)
        #expect(ResetPassKind(raw: "bogus") == .other("bogus"))
        #expect(ResetPassKind(raw: "bogus")?.rawValue == "bogus")
        for malformed in ["", "Five_hour", "five-hour", "x1", String(repeating: "a", count: 33)] {
            #expect(ResetPassKind(raw: malformed) == nil, "\(malformed)")
        }
        #expect(ResetPassKind(raw: String(repeating: "a", count: 32)) != nil)
    }

    /// 옛 기록의 종류는 입력에서 빠져도 그대로 읽히고 같은 문자열로 다시 쓰인다.
    @Test func recordedKindsRoundTrip() {
        for raw in ["five_hour", "seven_day", "unknown", "both", "bogus"] {
            #expect(ResetPassKind(raw: raw)?.rawValue == raw, "\(raw)")
        }
    }

    @Test func inputAcceptsOnlyBothAndFiveHour() {
        #expect(ResetPassKind(input: "both") == .both)
        #expect(ResetPassKind(input: "five_hour") == .fiveHour)
        for rejected in ["seven_day", "unknown", "", "BOTH", "Five_hour", "bogus"] {
            #expect(ResetPassKind(input: rejected) == nil, "\(rejected)")
        }
    }

    @Test func coveredWindows() {
        #expect(ResetPassKind.fiveHour.coveredWindows == [.fiveHour])
        #expect(ResetPassKind.sevenDay.coveredWindows == [.sevenDay])
        #expect(ResetPassKind.both.coveredWindows == [.fiveHour, .sevenDay])
        #expect(ResetPassKind.unknown.coveredWindows.isEmpty)
        #expect(ResetPassKind.other("bogus").coveredWindows.isEmpty)
    }

    @Test func passIDShape() {
        #expect(ResetPassValidator.isPassID("rp-0000000a"))
        #expect(ResetPassValidator.isPassID("rp-deadbeef"))
        for bad in ["rp-0000000A", "rp-000000a", "rp-0000000ab", "xp-0000000a", "rp-0000000g", ""] {
            #expect(!ResetPassValidator.isPassID(bad), "\(bad)")
        }
        #expect(ResetPassValidator.isPassID(ResetPassStore.randomID()))
    }

    @Test func derivedState() {
        let pass = ResetPass(id: "rp-00000001", account: "work", kind: .sevenDay, expiresAtEpoch: 200,
                             addedAtEpoch: 100, usedAtEpoch: nil, note: nil)
        #expect(pass.isHeld(now: 199))
        #expect(!pass.isHeld(now: 200))
        #expect(pass.endedAtEpoch(now: 199) == nil)
        #expect(pass.endedAtEpoch(now: 300) == 200)
        let used = ResetPass(id: "rp-00000002", account: "work", kind: .sevenDay, expiresAtEpoch: 200,
                             addedAtEpoch: 100, usedAtEpoch: 150, note: nil)
        #expect(!used.isHeld(now: 120))
        #expect(used.endedAtEpoch(now: 120) == 150)
    }

    private func violations(_ text: String) throws -> [String] {
        ResetPassValidator.violations(of: try CanonJSON.parse(Array(text.utf8))).map(\.reason)
    }

    private func document(_ passes: [String]) -> String {
        "{\"schema\": \"cc-lane-reset-passes v1\", \"passes\": [\(passes.joined(separator: ", "))]}"
    }

    private func pass(id: String = "rp-0000000a", account: String = "\"work\"", kind: String = "\"unknown\"",
                      expires: String = "1800043200", note: String = "null") -> String {
        "{\"id\": \"\(id)\", \"account\": \(account), \"kind\": \(kind), \"expires_at_epoch\": \(expires), "
            + "\"added_at_epoch\": 1799900000, \"used_at_epoch\": null, \"note\": \(note)}"
    }

    @Test func validatorAcceptsContractDocument() throws {
        #expect(try violations(document([pass(), pass(id: "rp-0000000b", kind: "\"bogus\"")])).isEmpty)
        #expect(try violations(document([])).isEmpty)
    }

    @Test func validatorFlagsEachBrokenField() throws {
        #expect(try violations("[]") == ["not-an-object"])
        #expect(try violations("{\"schema\": \"x\", \"passes\": []}") == ["schema"])
        #expect(try violations("{\"schema\": \"cc-lane-reset-passes v1\"}") == ["passes-not-an-array"])
        #expect(try violations(document(["1"])) == ["pass-not-an-object"])
        #expect(try violations(document([pass(id: "rp-1")])) == ["id"])
        #expect(try violations(document([pass(), pass()])) == ["id-duplicate"])
        #expect(try violations(document([pass(account: "\"\"")])) == ["account"])
        #expect(try violations(document([pass(kind: "\"Bad\"")])) == ["kind"])
        #expect(try violations(document([pass(expires: "1.5")])) == ["expires_at_epoch"])
        #expect(try violations(document([pass(note: "3")])) == ["note"])
        let long = "\"" + String(repeating: "가", count: 201) + "\""
        #expect(try violations(document([pass(note: long)])) == ["note-too-long"])
        let limit = "\"" + String(repeating: "가", count: 200) + "\""
        #expect(try violations(document([pass(note: limit)])).isEmpty)
    }

    @Test func heldIsSortedByExpiryThenID() {
        let record = ResetPassRecord(passes: [
            ResetPass(id: "rp-00000003", account: "work", kind: .sevenDay, expiresAtEpoch: 500, addedAtEpoch: 0,
                      usedAtEpoch: nil, note: nil),
            ResetPass(id: "rp-00000002", account: "work", kind: .fiveHour, expiresAtEpoch: 300, addedAtEpoch: 0,
                      usedAtEpoch: nil, note: nil),
            ResetPass(id: "rp-00000001", account: "work", kind: .unknown, expiresAtEpoch: 300, addedAtEpoch: 0,
                      usedAtEpoch: nil, note: nil),
            ResetPass(id: "rp-00000004", account: "work", kind: .sevenDay, expiresAtEpoch: 50, addedAtEpoch: 0,
                      usedAtEpoch: nil, note: nil),
            ResetPass(id: "rp-00000005", account: "other", kind: .sevenDay, expiresAtEpoch: 400, addedAtEpoch: 0,
                      usedAtEpoch: nil, note: nil),
        ])
        #expect(record.held(account: "work", now: 100).map(\.id) == ["rp-00000001", "rp-00000002", "rp-00000003"])
    }
}
