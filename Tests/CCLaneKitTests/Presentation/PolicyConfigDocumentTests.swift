import Testing
import Foundation
@testable import CCLaneKit

private struct SilentAuthorizer: NotificationAuthorizing {
    func authorizationStatus() async -> NotificationAuthorization { .denied }
    func requestAuthorization() async -> Bool { false }
}

// 계정별 상단바 토글과 monitor-only 표시의 상태 전이, 그리고 config 의 read-modify-write.
@Suite struct PolicyConfigDocumentTests {
    private static let base = """
    {
      "interactiveReserve": 1,
      "thresholds": {"soft": 0.9, "hard": 0.97},
      "lanes": {
        "cc":  {"pool": [{"slug": "b", "priority": 2}, {"slug": "a", "priority": 1}], "crossBorrow": true},
        "cci": {"pool": [{"slug": "c", "priority": 1}]}
      },
      "accounts": {"a": {"note": "메인"}}
    }
    """

    private func document() throws -> (PolicyConfigDocument, URL) {
        let dir = try presentationTemporaryDirectory()
        let url = dir.appendingPathComponent(AppLayout.configFileName)
        try Data(Self.base.utf8).write(to: url)
        return (PolicyConfigDocument(url: url), dir)
    }

    private func object(at url: URL) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    @Test func priorityListsAreReadInPriorityOrder() throws {
        let (doc, dir) = try document()
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = try doc.load()
        #expect(config.priorityByLane["cc"] == ["a", "b"])
        #expect(config.priorityByLane["cci"] == ["c"])
        #expect(config.showsInMenuBar("a"))
    }

    /// 토글을 끄고 켜는 전이가 디스크와 파생 행에 그대로 드러난다.
    @Test func menuBarToggleTransitions() throws {
        let (doc, dir) = try document()
        defer { try? FileManager.default.removeItem(at: dir) }
        let usage = UsageSnapshot(fileFailure: nil, accounts: [:])

        let off = try doc.setShowInMenuBar(false, slug: "a")
        #expect(!off.showsInMenuBar("a"))
        #expect(try doc.load() == off)
        let rowsOff = AccountPresentation.rows(usage: usage, config: off)
        #expect(rowsOff.first { $0.id == "a" }?.showsInMenuBar == false)
        let orderedOff = AccountPresentation.orderedAccountRows(rows: rowsOff, interactiveID: "cc", borrow: nil)
        #expect(!orderedOff.contains { $0.id == "a" })
        #expect(AccountPresentation.hiddenCount(rows: rowsOff, interactiveID: "cc", borrow: nil) == 1)

        let on = try doc.setShowInMenuBar(true, slug: "a")
        #expect(on.showsInMenuBar("a"))
        let rowsOn = AccountPresentation.rows(usage: usage, config: on)
        let orderedOn = AccountPresentation.orderedAccountRows(rows: rowsOn, interactiveID: "cc", borrow: nil)
        #expect(orderedOn.first?.id == "a")
        #expect(AccountPresentation.hiddenCount(rows: rowsOn, interactiveID: "cc", borrow: nil) == 0)
    }

    /// 앱이 메모리에 든 사본이 아니라 디스크에서 새로 읽은 문서에 키 하나만 바꾼다 — 그 사이
    /// 사용자가 손으로 고친 priority 와 새로 더한 키가 토글 뒤에도 남는다.
    @Test func toggleReadModifyWritePreservesInterveningHandEdits() throws {
        let (doc, dir) = try document()
        defer { try? FileManager.default.removeItem(at: dir) }
        _ = try doc.load()

        var edited = try object(at: doc.url)
        edited["interactiveReserve"] = 0
        edited["daemon"] = ["enabled": false]
        var lanes = edited["lanes"] as! [String: Any]
        var cc = lanes["cc"] as! [String: Any]
        cc["pool"] = [["slug": "b", "priority": 1], ["slug": "a", "priority": 2]]
        lanes["cc"] = cc
        edited["lanes"] = lanes
        try JSONSerialization.data(withJSONObject: edited).write(to: doc.url)

        let after = try doc.setShowInMenuBar(false, slug: "b")
        let written = try object(at: doc.url)
        #expect(written["interactiveReserve"] as? Int == 0)
        #expect((written["daemon"] as? [String: Any])?["enabled"] as? Bool == false)
        #expect((written["thresholds"] as? [String: Any])?["hard"] as? Double == 0.97)
        #expect(((written["lanes"] as? [String: Any])?["cc"] as? [String: Any])?["crossBorrow"] as? Bool == true)
        let accounts = try #require(written["accounts"] as? [String: Any])
        #expect((accounts["a"] as? [String: Any])?["note"] as? String == "메인")
        #expect((accounts["b"] as? [String: Any])?["showInMenuBar"] as? Bool == false)
        #expect(after.priorityByLane["cc"] == ["b", "a"])
    }

    /// 차용 스위치가 켜진 문서에서 토글을 한 번 해도 `borrow` 객체가 그대로 남는다.
    @Test func toggleKeepsBorrowSwitch() throws {
        let (doc, dir) = try document()
        defer { try? FileManager.default.removeItem(at: dir) }
        var edited = try object(at: doc.url)
        edited["borrow"] = ["enabled": true]
        try JSONSerialization.data(withJSONObject: edited).write(to: doc.url)
        #expect(BorrowSwitch(file: doc.url).isEnabled())

        try doc.setShowInMenuBar(false, slug: "a")
        let written = try object(at: doc.url)
        let borrow = try #require(written["borrow"] as? [String: Any])
        #expect(borrow.count == 1)
        #expect(borrow["enabled"] as? Bool == true)
        #expect(BorrowSwitch(file: doc.url).isEnabled())
    }

    /// 자동 스왑을 끈 문서에서 토글을 해도 `autoSwap` 객체가 그대로 남고, Kit 해석기도 여전히 꺼짐으로 읽는다.
    @Test func toggleKeepsAutoSwapSwitch() throws {
        let (doc, dir) = try document()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(try doc.load().autoSwap == .disabled)
        var edited = try object(at: doc.url)
        edited["autoSwap"] = ["enabled": false, "note": "x"]
        try JSONSerialization.data(withJSONObject: edited).write(to: doc.url)
        #expect(try doc.load().autoSwap == .disabled)

        let after = try doc.setShowInMenuBar(false, slug: "a")
        #expect(after.autoSwap == .disabled)
        let written = try object(at: doc.url)
        let autoSwap = try #require(written["autoSwap"] as? [String: Any])
        #expect(autoSwap.count == 2)
        #expect(autoSwap["enabled"] as? Bool == false)
        #expect(AutoSwapSwitch(file: doc.url).read() == .disabled)
        #expect(try doc.load() == after)
    }

    /// 키 없는 문서와 없는 문서에서 자동 스왑은 꺼짐이다.
    @Test func autoSwapIsOffWithoutTheSwitch() throws {
        let (doc, dir) = try document()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(try doc.load().autoSwap == .disabled)
        #expect(PolicyConfig.empty.autoSwap == .disabled)
        #expect(PolicyConfigDocument.interpret([:]).autoSwap == .disabled)
        let missing = PolicyConfigDocument(url: dir.appendingPathComponent("absent.json"))
        #expect(try missing.load().autoSwap == .disabled)
    }

    /// 스위치와 현재 판 동의가 함께 있으면 켜짐이고, 스위치만 있으면 꺼짐이다.
    @Test func autoSwapNeedsTheSwitchAndConsent() throws {
        let (doc, dir) = try document()
        defer { try? FileManager.default.removeItem(at: dir) }
        var edited = try object(at: doc.url)
        edited["autoSwap"] = ["enabled": true]
        try JSONSerialization.data(withJSONObject: edited).write(to: doc.url)
        #expect(try doc.load().autoSwap == .disabled)
        try FeatureConsent(file: doc.url).record(.autoSwap, at: Date(timeIntervalSince1970: 1_700_000_000))
        #expect(try doc.load().autoSwap == .enabled)
    }

    /// 상단바 토글과 정렬 기준 쓰기 뒤에도 `consent` 가 값으로 남고, Kit 해석기가 여전히 켜짐으로 읽는다.
    @Test func menuWritesKeepConsent() throws {
        let (doc, dir) = try document()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FeatureSwitch(feature: .autoSwap, file: doc.url).setEnabled(true)
        try FeatureConsent(file: doc.url).record(.autoSwap, at: Date(timeIntervalSince1970: 1_700_000_000))
        try FeatureConsent(file: doc.url).record(.borrowStart, at: Date(timeIntervalSince1970: 1_700_000_100))
        let before = try #require(try object(at: doc.url)["consent"] as? NSDictionary)

        let toggled = try doc.setShowInMenuBar(false, slug: "a")
        #expect(toggled.autoSwap == .enabled)
        let sorted = try doc.setAccountSort(.weeklyRoom)
        #expect(sorted.autoSwap == .enabled)

        let after = try #require(try object(at: doc.url)["consent"] as? NSDictionary)
        #expect(after == before)
        #expect(AutoSwapSwitch(file: doc.url).read() == .enabled)
        #expect(FeatureConsent(file: doc.url).hasCurrent(.borrowStart))
        #expect(try doc.load().autoSwap == .enabled)
    }

    /// 형태가 틀린 자동 스왑 설정은 꺼짐이고 메뉴에 설정 문제로 보인다. 숫자 `1` 도 형태 오류다.
    @Test(arguments: [
        (#"{"autoSwap":{"enabled":1}}"#, AutoSwapProblem.enabledNotABool),
        (#"{"autoSwap":"off"}"#, .autoSwapNotAnObject),
    ])
    @MainActor
    func malformedAutoSwapIsAConfigProblem(text: String, problem: AutoSwapProblem) throws {
        let (doc, dir) = try document()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data(text.utf8).write(to: doc.url)
        let config = try doc.load()
        #expect(config.autoSwap == .invalid(problem))

        let state = EngineState(notifications: NotificationGate(authorizer: SilentAuthorizer()))
        state.applyConfig(config)
        #expect(state.autoSwap == .invalid(problem))
        #expect(state.configProblem?.contains(problem.rawValue) == true)
        #expect(state.health == .degraded)

        try Data(#"{"autoSwap":{"enabled":false}}"#.utf8).write(to: doc.url)
        state.applyConfig(try doc.load())
        #expect(state.autoSwap == .disabled)
        #expect(state.configProblem == nil)
    }

    /// 문서가 객체가 아니면 읽기는 실패하고, 그 실패가 자동 스왑을 꺼짐으로 바꾼다.
    @Test @MainActor func unreadableDocumentTurnsAutoSwapOff() throws {
        let (doc, dir) = try document()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("[1]".utf8).write(to: doc.url)
        let state = EngineState(notifications: NotificationGate(authorizer: SilentAuthorizer()))
        do {
            state.applyConfig(try doc.load())
            Issue.record("객체가 아닌 문서는 읽기 실패여야 한다")
        } catch {
            #expect(error == .notAJSONObject)
            state.applyConfigProblem("설정을 읽지 못했습니다", autoSwap: error.autoSwap)
        }
        #expect(state.autoSwap == .invalid(.notAJSONObject))
        #expect(PolicyConfigError.writeFailed("x").autoSwap == nil)
    }

    /// 깨진 문서는 되쓰지 않는다 — 반쯤 고친 사용자 문서를 한 키짜리 문서로 덮으면 안 된다.
    @Test func brokenDocumentIsNotOverwritten() throws {
        let (doc, dir) = try document()
        defer { try? FileManager.default.removeItem(at: dir) }
        let broken = Data("{ \"lanes\": ".utf8)
        try broken.write(to: doc.url)
        #expect(throws: PolicyConfigError.notAJSONObject) {
            try doc.setShowInMenuBar(false, slug: "a")
        }
        #expect(try Data(contentsOf: doc.url) == broken)
    }

    @Test func missingDocumentReadsEmptyAndToggleCreatesIt() throws {
        let dir = try presentationTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let doc = PolicyConfigDocument(url: dir.appendingPathComponent(AppLayout.configFileName))
        #expect(try doc.load() == .empty)
        try doc.setShowInMenuBar(false, slug: "a")
        #expect(try doc.load().menuBarToggles == ["a": false])
    }

    /// 정렬 기준은 `menu.accountSort` 하나만 바꿔 쓰고 `menu` 안팎의 나머지 키를 보존한다. 같은 경로로 새로 만든
    /// 문서도 고른 기준을 읽는다 — 재시작 뒤에도 유지된다.
    @Test func accountSortWritesOneKeyAndSurvivesRelaunch() throws {
        let (doc, dir) = try document()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(try doc.load().accountSort == .id)
        var edited = try object(at: doc.url)
        edited["borrow"] = ["enabled": true]
        edited["autoSwap"] = ["enabled": false]
        edited["menu"] = ["other": "keep"]
        try JSONSerialization.data(withJSONObject: edited).write(to: doc.url)

        let after = try doc.setAccountSort(.weeklyRoom)
        #expect(after.accountSort == .weeklyRoom)
        #expect(after.autoSwap == .disabled)
        let written = try object(at: doc.url)
        let menu = try #require(written["menu"] as? [String: Any])
        #expect(menu.count == 2)
        #expect(menu["accountSort"] as? String == "weeklyRoom")
        #expect(menu["other"] as? String == "keep")
        #expect((written["borrow"] as? [String: Any])?["enabled"] as? Bool == true)
        #expect((written["autoSwap"] as? [String: Any])?["enabled"] as? Bool == false)
        #expect(((written["accounts"] as? [String: Any])?["a"] as? [String: Any])?["note"] as? String == "메인")
        #expect(((written["lanes"] as? [String: Any])?["cc"] as? [String: Any])?["crossBorrow"] as? Bool == true)
        #expect(after.priorityByLane["cc"] == ["a", "b"])

        let relaunched = PolicyConfigDocument(url: doc.url)
        #expect(try relaunched.load().accountSort == .weeklyRoom)
        #expect(try relaunched.load() == after)
    }

    /// 키가 없거나, 문자열이 아니거나, 모르는 값이면 id 순이다.
    @Test(arguments: [
        #"{}"#,
        #"{"menu":{}}"#,
        #"{"menu":{"accountSort":1}}"#,
        #"{"menu":{"accountSort":"newest"}}"#,
        #"{"menu":"weeklyRoom"}"#,
        #"{"accountSort":"weeklyRoom"}"#,
    ])
    func malformedAccountSortReadsAsID(text: String) throws {
        let (doc, dir) = try document()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data(text.utf8).write(to: doc.url)
        #expect(try doc.load().accountSort == .id)
    }

    /// `menu` 가 객체가 아니면 기준을 고를 때 객체로 바꿔 쓴다.
    @Test func accountSortReplacesANonObjectMenu() throws {
        let (doc, dir) = try document()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data(#"{"menu":"x","lanes":{}}"#.utf8).write(to: doc.url)
        try doc.setAccountSort(.fiveHourRoom)
        let written = try object(at: doc.url)
        #expect(written["menu"] as? [String: String] == ["accountSort": "fiveHourRoom"])
        #expect(written["lanes"] as? [String: Any] != nil)
        #expect(try doc.load().accountSort == .fiveHourRoom)
    }

    /// 객체가 아닌 문서에는 기준을 쓰지 않는다.
    @Test func accountSortDoesNotOverwriteABrokenDocument() throws {
        let (doc, dir) = try document()
        defer { try? FileManager.default.removeItem(at: dir) }
        let broken = Data("[1]".utf8)
        try broken.write(to: doc.url)
        #expect(throws: PolicyConfigError.notAJSONObject) {
            try doc.setAccountSort(.weeklyRoom)
        }
        #expect(try Data(contentsOf: doc.url) == broken)
    }

    @Test func accountSortCreatesAMissingDocument() throws {
        let dir = try presentationTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let doc = PolicyConfigDocument(url: dir.appendingPathComponent(AppLayout.configFileName))
        try doc.setAccountSort(.weeklyResetSoon)
        let written = try object(at: doc.url)
        #expect(Set(written.keys) == ["menu"])
        #expect(try doc.load().accountSort == .weeklyResetSoon)
    }

    /// 계정 집합은 사용량 파일 ∪ 우선순위이고, monitor-only 는 어느 레인 우선순위에도 없는 계정이다.
    /// 우선순위에 오르거나 내려가는 전이가 곧바로 표시에 반영된다.
    @Test func monitorOnlyIsDerivedFromLanePriorities() throws {
        let (doc, dir) = try document()
        defer { try? FileManager.default.removeItem(at: dir) }
        let usage = UsageSnapshot(fileFailure: nil, accounts: [
            "a": .unknown(id: "a", reason: .windowStale),
            "m": .unknown(id: "m", reason: .windowStale),
        ])
        let config = try doc.load()
        let rows = AccountPresentation.rows(usage: usage, config: config)
        #expect(rows.map(\.id) == ["a", "b", "c", "m"])
        #expect(rows.first { $0.id == "m" }?.isMonitorOnly == true)
        #expect(rows.first { $0.id == "a" }?.isMonitorOnly == false)
        #expect(rows.first { $0.id == "a" }?.lanes == ["cc"])
        // 사용량이 아직 없는 우선순위 계정도 행으로 나타나며 unknown 이다.
        #expect(rows.first { $0.id == "b" }?.usage.fiveHour == .unknown(.accountAbsent))

        var edited = try object(at: doc.url)
        edited["lanes"] = ["cci": ["pool": [["slug": "m", "priority": 1]]]]
        try JSONSerialization.data(withJSONObject: edited).write(to: doc.url)
        let moved = AccountPresentation.rows(usage: usage, config: try doc.load())
        #expect(moved.first { $0.id == "m" }?.isMonitorOnly == false)
        #expect(moved.first { $0.id == "a" }?.isMonitorOnly == true)
    }
}
