import Testing
import Foundation
@testable import CCLaneKit

/// `account set <id> --interactive-lending auto` 뒤의 안내 — 대여는 cc-cmds 런에만 가므로, cc-cmds 상태가 없는
/// 기기에서만 등록이 지금은 아무 실행에도 닿지 않는다고 알린다.
@Suite(.offPool) struct LendingEnrollmentNoteTests {
    private let trash = FixtureTrash()

    private static let note = "대여는 cc-cmds 런에만 갑니다 — 이 기기에는 cc-cmds 가 없어 지금은 빌려 갈 실행이 없습니다."

    /// cc-cmds 상태가 없을 때 `auto` 등록만 안내를 낸다.
    @Test func autoWithoutCCCmdsGetsTheNote() {
        #expect(AccountGuidance.lendingEnrollmentNote(lending: .auto, ccCmdsStatePresent: false) == Self.note)
    }

    /// cc-cmds 상태가 있거나 다른 수정이면 아무것도 내지 않는다.
    @Test func otherCasesAreSilent() {
        #expect(AccountGuidance.lendingEnrollmentNote(lending: .auto, ccCmdsStatePresent: true) == nil)
        #expect(AccountGuidance.lendingEnrollmentNote(lending: nil, ccCmdsStatePresent: false) == nil)
        #expect(AccountGuidance.lendingEnrollmentNote(lending: nil, ccCmdsStatePresent: true) == nil)
    }

    /// 판정은 인벤토리 환경의 cc-cmds 상태 디렉터리를 본다 — 없으면 안내, 만들면 침묵.
    @Test func presenceFollowsTheStateDirectory() throws {
        let fixture = try InventoryFixture(trash: trash)
        let state = fixture.environment.ccCmdsStateDirectory
        let before = CCCmdsPresence.probe(stateDirectory: state) == .present
        #expect(AccountGuidance.lendingEnrollmentNote(lending: .auto, ccCmdsStatePresent: before) == Self.note)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        let after = CCCmdsPresence.probe(stateDirectory: state) == .present
        #expect(AccountGuidance.lendingEnrollmentNote(lending: .auto, ccCmdsStatePresent: after) == nil)
    }

    /// CLI 의 `set` 은 `auto` 등록일 때만 cc-cmds 상태를 보고 안내를 stdout 에 낸다.
    @Test func setPrintsTheNoteOnlyForAuto() throws {
        let url = packageRootDirectory().appendingPathComponent("Sources/cc-lane/AccountCommands.swift")
        let text = try String(contentsOf: url, encoding: .utf8)
        let guardLine = try #require(text.range(of: "if lending == .auto {"))
        let rest = text[guardLine.upperBound...]
        let probe = try #require(rest.range(of: "CCCmdsPresence.probe(stateDirectory: engine.environment.ccCmdsStateDirectory)"))
        let note = try #require(rest.range(of: "AccountGuidance.lendingEnrollmentNote(lending: lending,"))
        let print = try #require(rest.range(of: "Console.out(note)"))
        #expect(probe.lowerBound < note.lowerBound)
        #expect(note.lowerBound < print.lowerBound)
    }
}
