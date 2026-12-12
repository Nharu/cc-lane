import Foundation
import Testing
@testable import CCLaneKit

/// 확인 입력 대역. 보인 줄과 읽기 호출 수를 모은다.
final class ConfirmationTranscript: @unchecked Sendable {
    private let lock = NSLock()
    private var shownLines: [String] = []
    private var answers: [String]
    private var readCount = 0

    init(answers: [String] = []) {
        self.answers = answers
    }

    func input(flag: Bool = false, interactive: Bool = false) -> ConfirmationInput {
        ConfirmationInput(flagGiven: flag, interactive: interactive,
                          show: { lines in self.lock.withLock { self.shownLines += lines } },
                          readLine: {
                              self.lock.withLock {
                                  self.readCount += 1
                                  return self.answers.isEmpty ? nil : self.answers.removeFirst()
                              }
                          })
    }

    var shown: [String] { lock.withLock { shownLines } }
    var reads: Int { lock.withLock { readCount } }
}

/// `cc-lane feature` 코어 — 고지 흐름, 동의 기록과 스위치의 한 번 쓰기, 형태 오류의 거절.
@Suite(.offPool) struct FeatureCommandTests {
    private let trash = FixtureTrash()
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func configFile(_ text: String?) throws -> URL {
        let directory = testTemporaryRoot
            .appendingPathComponent("cc-lane-feature-command-\(UUID().uuidString)", isDirectory: true)
        trash.track(directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("cc-swap.config.json")
        if let text { try Data(text.utf8).write(to: file) }
        return file
    }

    private func core(_ file: URL) -> FeatureCommandCore {
        FeatureCommandCore(file: file, clock: { Self.now })
    }

    private func object(at url: URL) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    private func bytes(_ url: URL) -> Data? {
        try? Data(contentsOf: url)
    }

    private static let seed = #"{"borrow":{"enabled":true},"menu":{"x":1}}"#

    // MARK: - enable

    /// 첫 사용 — 정책 설정 파일의 디렉터리가 아직 없어도 동의와 함께 켜고, 그 디렉터리를 만든다.
    @Test func enableCreatesTheMissingConfigDirectory() throws {
        let base = testTemporaryRoot
            .appendingPathComponent("cc-lane-feature-command-\(UUID().uuidString)", isDirectory: true)
        trash.track(base)
        let file = base.appendingPathComponent(".config/cc-lane/cc-swap.config.json")
        let report = core(file).enable(.autoSwap, input: ConfirmationTranscript().input(flag: true))
        #expect(report == FeatureCommandReport(exit: 0, out: ["auto-swap: 켜짐"], err: []))
        #expect(FeatureConsent(file: file).hasCurrent(.autoSwap))
        #expect(core(file).disable(.autoLending).exit == 0)
    }

    @Test(arguments: Feature.allCases)
    func nonInteractiveWithoutTheFlagIsRefusedAndLeavesTheFile(feature: Feature) throws {
        for text in [nil, Self.seed] {
            let file = try configFile(text)
            let before = bytes(file)
            let transcript = ConfirmationTranscript(answers: ["yes"])
            let report = core(file).enable(feature, input: transcript.input())
            #expect(report.exit == 1)
            #expect(report.err == ["cc-lane: 거부: consent_required"])
            #expect(bytes(file) == before)
            #expect(transcript.shown == RiskNotices.notice(feature.notice).lines)
            #expect(transcript.reads == 0)
        }
    }

    @Test(arguments: Feature.allCases)
    func acceptRiskShowsTheNoticeRecordsConsentAndTurnsOn(feature: Feature) throws {
        let file = try configFile(Self.seed)
        let transcript = ConfirmationTranscript()
        let report = core(file).enable(feature, input: transcript.input(flag: true))
        #expect(report == FeatureCommandReport(exit: 0, out: ["\(feature.id): 켜짐"], err: []))
        #expect(transcript.shown == RiskNotices.notice(feature.notice).lines)
        #expect(transcript.reads == 0)

        let root = try object(at: file)
        let consent = try #require((root["consent"] as? [String: Any])?[feature.id] as? [String: Any])
        #expect(consent["version"] as? Int == 1)
        #expect(consent["acceptedAt"] as? String == FeatureConsent.timestamp(Self.now))
        #expect((root[feature.rawValue] as? [String: Any])?["enabled"] as? Bool == true)
        #expect((root["borrow"] as? [String: Any])?["enabled"] as? Bool == true)
        #expect((root["menu"] as? [String: Any])?["x"] as? Int == 1)
        #expect(FeatureSwitch(feature: feature, file: file).state() == .on)
    }

    @Test func interactiveYesHasTheSameResult() throws {
        let file = try configFile(nil)
        let transcript = ConfirmationTranscript(answers: ["  yes \n"])
        let report = core(file).enable(.autoLending, input: transcript.input(interactive: true))
        #expect(report.exit == 0)
        #expect(transcript.shown == RiskNotices.notice(.autoLending).lines + [RiskConsentGate.question])
        #expect(transcript.reads == 1)
        #expect(FeatureSwitch(feature: .autoLending, file: file).state() == .on)
        #expect(FeatureConsent(file: file).hasCurrent(.autoLending))
    }

    @Test func interactiveOtherAnswersAreRefused() throws {
        for answers in [["no"], ["YES"], ["y"], ["yes please"], []] {
            let file = try configFile(Self.seed)
            let before = bytes(file)
            let transcript = ConfirmationTranscript(answers: answers)
            let report = core(file).enable(.autoSwap, input: transcript.input(interactive: true))
            #expect(report.exit == 1, "\(answers)")
            #expect(report.err == ["cc-lane: 거부: consent_required"], "\(answers)")
            #expect(bytes(file) == before, "\(answers)")
            #expect(transcript.reads == 1, "\(answers)")
        }
    }

    /// 현재 판 동의가 있으면 고지는 보이되 묻지 않고, 동의 시각을 고쳐 쓰지 않는다.
    @Test func currentConsentIsNotAskedAgain() throws {
        let file = try configFile(#"{"consent":{"auto-swap":{"version":1,"acceptedAt":"2026-01-01T00:00:00Z"}}}"#)
        let transcript = ConfirmationTranscript()
        let report = core(file).enable(.autoSwap, input: transcript.input(interactive: true))
        #expect(report.exit == 0)
        #expect(transcript.reads == 0)
        #expect(transcript.shown == RiskNotices.notice(.autoSwap).lines)
        let root = try object(at: file)
        let entry = (root["consent"] as? [String: Any])?["auto-swap"] as? [String: Any]
        #expect(entry?["acceptedAt"] as? String == "2026-01-01T00:00:00Z")
        #expect(FeatureSwitch(feature: .autoSwap, file: file).state() == .on)
    }

    @Test func enablingTwiceIsStable() throws {
        let file = try configFile(nil)
        let subject = core(file)
        #expect(subject.enable(.profileCheck, input: ConfirmationTranscript().input(flag: true)).exit == 0)
        #expect(subject.enable(.profileCheck, input: ConfirmationTranscript().input(flag: true)).exit == 0)
        #expect(FeatureSwitch(feature: .profileCheck, file: file).state() == .on)
    }

    // MARK: - 형태 오류

    @Test func misshapenKeysAreNamedAndLeaveTheFile() throws {
        let cases: [(String, Feature, String, String)] = [
            (#"{"consent":true}"#, .autoSwap, "config_key_not_object", "consent"),
            (#"{"consent":{"auto-lending":3}}"#, .autoLending, "config_key_not_object", "consent.auto-lending"),
            (#"{"profileCheck":true}"#, .profileCheck, "config_key_not_object", "profileCheck"),
            ("[1]", .autoSwap, "config_not_object", ""),
            (#"{ "autoSwap": "#, .autoSwap, "config_not_object", ""),
        ]
        for (text, feature, token, key) in cases {
            let file = try configFile(text)
            let before = bytes(file)
            let transcript = ConfirmationTranscript()
            let report = core(file).enable(feature, input: transcript.input(flag: true))
            #expect(report.exit == 1, "\(text)")
            #expect(report.err.first == "cc-lane: 거부: \(token)", "\(text)")
            if !key.isEmpty {
                #expect(report.err.contains { $0.contains("객체가 아닌 키: \(key) ") }, "\(text)")
            }
            #expect(bytes(file) == before, "\(text)")
            // 형태 오류는 묻기 전에 거절한다.
            #expect(transcript.shown.isEmpty, "\(text)")
        }
    }

    @Test func disableOnAMisshapenFeatureEntryIsRefused() throws {
        let file = try configFile(#"{"autoSwap":"on"}"#)
        let before = bytes(file)
        let report = core(file).disable(.autoSwap)
        #expect(report.exit == 1)
        #expect(report.err.first == "cc-lane: 거부: config_key_not_object")
        #expect(report.err.contains { $0.contains("autoSwap") })
        #expect(bytes(file) == before)
    }

    // MARK: - disable·status

    @Test func disableTurnsOnlyTheSwitchOffAndKeepsConsent() throws {
        let file = try configFile(Self.seed)
        let subject = core(file)
        #expect(subject.enable(.autoSwap, input: ConfirmationTranscript().input(flag: true)).exit == 0)
        let report = subject.disable(.autoSwap)
        #expect(report == FeatureCommandReport(exit: 0, out: ["auto-swap: 꺼짐"], err: []))
        let root = try object(at: file)
        #expect((root["autoSwap"] as? [String: Any])?["enabled"] as? Bool == false)
        #expect(FeatureConsent(file: file).hasCurrent(.autoSwap))
        #expect((root["borrow"] as? [String: Any])?["enabled"] as? Bool == true)
    }

    @Test func statusDistinguishesTheThreeStates() throws {
        let file = try configFile(#"""
            {"autoSwap":{"enabled":true},"autoLending":{"enabled":false},"profileCheck":{"enabled":true},
             "consent":{"auto-swap":{"version":1,"acceptedAt":"2026-01-01T00:00:00Z"}}}
            """#)
        let report = core(file).status()
        #expect(report == FeatureCommandReport(
            exit: 0, out: ["auto-swap: 켜짐", "auto-lending: 꺼짐", "profile-check: 꺼짐(동의 필요)"], err: []))
        let missing = core(try configFile(nil)).status()
        #expect(missing.out == ["auto-swap: 꺼짐", "auto-lending: 꺼짐", "profile-check: 꺼짐"])
    }

    @Test func featureIDsResolve() {
        #expect(FeatureCommandCore.feature(id: "auto-swap") == .autoSwap)
        #expect(FeatureCommandCore.feature(id: "auto-lending") == .autoLending)
        #expect(FeatureCommandCore.feature(id: "profile-check") == .profileCheck)
        #expect(FeatureCommandCore.feature(id: "autoSwap") == nil)
        #expect(FeatureCommandCore.feature(id: "borrow-enable") == nil)
    }

    // MARK: - CLI 소스 판독

    private func cliSource(_ name: String) throws -> String {
        try String(contentsOf: packageRootDirectory().appendingPathComponent("Sources/cc-lane/\(name)"),
                   encoding: .utf8)
    }

    /// 두 명령은 정책 설정 파일 경로를 위치 함수로만 얻는다.
    @Test(arguments: ["FeatureCommands.swift", "BorrowCommands.swift"])
    func cliTakesThePolicyFileFromTheLocationFunction(name: String) throws {
        let source = try cliSource(name)
        #expect(!source.contains("cc-swap.config.json"))
        #expect(source.contains("FeatureSwitch.policyConfigFile("))
    }

    /// `feature` 명령은 XDG 상태·설정 홈에 기대지 않는다 — 앱 환경과 셸의 XDG 값이 달라도 같은 파일을 쓴다.
    @Test func featureCommandDoesNotReadTheXDGEnvironment() throws {
        let source = try cliSource("FeatureCommands.swift")
        #expect(!source.contains("environmentPreflight"))
        #expect(!source.contains("XDG_"))
        #expect(source.contains("FeatureCommandCore("))
    }
}
