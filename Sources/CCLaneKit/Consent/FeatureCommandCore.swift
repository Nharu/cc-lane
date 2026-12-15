import Foundation

// `cc-lane feature` 동사 셋의 판단과, `feature enable`·`borrow enable`·`borrow start`·`account add` 가 함께 쓰는
// 확인 입력. 실행 타깃은 터미널 판정과 줄 읽기만 맡아 `ConfirmationInput` 을 만들고, 돌려받은 줄을 쓰기만 한다.

// MARK: - 확인 입력

/// 위험 고지와 본인 계정 확인이 받는 확인 수단.
///
/// 기본값은 비대화형이고 플래그가 없으며 아무것도 보이지 않는다 — 어느 확인도 통과하지 않는 입력이다.
package struct ConfirmationInput: Sendable {
    /// 비대화형 확인 플래그(`--accept-risk`·`--own-account`)를 받았는지.
    package let flagGiven: Bool
    /// 표준 입력이 터미널인지.
    package let interactive: Bool
    /// 고지와 질문 줄을 표준 출력에 낸다.
    package let show: @Sendable ([String]) -> Void
    /// 표준 입력에서 한 줄을 읽는다. 입력이 끝났으면 `nil` 이다.
    package let readLine: @Sendable () -> String?

    package init(flagGiven: Bool = false, interactive: Bool = false,
                 show: @escaping @Sendable ([String]) -> Void = { _ in },
                 readLine: @escaping @Sendable () -> String? = { nil }) {
        self.flagGiven = flagGiven
        self.interactive = interactive
        self.show = show
        self.readLine = readLine
    }

    /// 확인 입력의 답. 플래그가 있으면 묻지 않고 수락하고, 대화형이면 질문 줄을 보인 뒤 읽은 줄의 앞뒤 공백을
    /// 뗀 값이 정확히 `yes` 일 때만 수락한다. 그 밖은 거절이다.
    func confirms(_ question: String) -> Bool {
        if flagGiven { return true }
        guard interactive else { return false }
        show([question])
        guard let answer = readLine() else { return false }
        return answer.trimmingCharacters(in: .whitespacesAndNewlines) == "yes"
    }
}

// MARK: - 고지 흐름

/// 고지 흐름이 읽고 쓰는 동의 기록. `FeatureConsent` 가 따르고, 시험은 대역을 넣는다.
protocol ConsentRecording: Sendable {
    func hasCurrent(_ id: RiskNoticeID) -> Bool
    func record(_ id: RiskNoticeID, at date: Date) throws(FeatureConfigError)
}

extension FeatureConsent: ConsentRecording {}

/// 정책 설정 파일이 놓일 디렉터리. 첫 사용에는 계정 홈 아래 그 디렉터리가 아직 없으므로, 쓰기 전에 소유자
/// 전용 권한으로 만든다(이미 있으면 그대로).
enum PolicyConfigDirectory {
    static func ensure(for file: URL) throws(FeatureConfigError) {
        do {
            try StoreIO.ensureDirectory(at: file.deletingLastPathComponent())
        } catch {
            throw .writeFailed(String(describing: error))
        }
    }
}

/// 정책 설정 파일의 동의 기록. 기록하기 전에 파일의 디렉터리를 만든다. 차용 조립이 이 꼴을 넘긴다.
struct PolicyFileConsent: ConsentRecording {
    let file: URL

    func hasCurrent(_ id: RiskNoticeID) -> Bool {
        FeatureConsent(file: file).hasCurrent(id)
    }

    func record(_ id: RiskNoticeID, at date: Date) throws(FeatureConfigError) {
        try PolicyConfigDirectory.ensure(for: file)
        try FeatureConsent(file: file).record(id, at: date)
    }
}

/// 고지 흐름의 결론.
package enum RiskConsentDecision: Equatable, Sendable {
    /// 현재 판 이상의 동의가 이미 있다. 다시 묻지 않고 기록하지 않는다.
    case alreadyConsented
    /// 이번에 확인을 받았다. 호출자가 동의를 기록한 뒤 진행한다.
    case accepted
    /// 확인을 받지 못했다. 호출자는 아무것도 바꾸지 않고 `consent_required` 로 끝낸다.
    case refused
}

/// 위험 고지 흐름 — 고지 문면을 보이고, 현재 판 동의가 있으면 진행하며, 없으면 확인 입력을 받는다.
///
/// `--accept-risk` 는 고지 출력을 생략하지 않고 확인 입력만 대신한다.
package enum RiskConsentGate {
    package static let question = "위 내용을 이해하고 이 기능을 사용하려면 yes 를 입력하십시오:"
    package static let refusalToken = "consent_required"

    static func decide(_ id: RiskNoticeID, hasCurrent: () -> Bool,
                       input: ConfirmationInput) -> RiskConsentDecision {
        input.show(RiskNotices.notice(id).lines)
        if hasCurrent() { return .alreadyConsented }
        return input.confirms(question) ? .accepted : .refused
    }
}

// MARK: - 설정 파일 쓰기 실패

/// 정책 설정 파일 쓰기 실패의 거절 줄. 어느 경우에도 파일은 바뀌지 않았다.
enum FeatureConfigRefusal {
    static let notObject = "config_not_object"
    static let keyNotObject = "config_key_not_object"
    static let readFailed = "config_read_failed"
    static let writeFailed = "config_write_failed"

    /// 거절 줄 하나와, 사람이 고칠 자리를 알리는 줄. 객체가 아닌 키는 그 키 이름을 적는다 — `consent` 는 지우면
    /// 되살릴 수 없는 동의 진술을 담으므로 덮어쓰지 않고 사람이 고치게 한다.
    static func lines(_ error: FeatureConfigError) -> [String] {
        switch error {
        case .notAJSONObject:
            return [refusalLine(notObject), "cc-lane: 정책 설정 파일의 최상위가 JSON 객체가 아니다"]
        case .notAnObject(let key):
            return [refusalLine(keyNotObject), "cc-lane: 객체가 아닌 키: \(key) — 그 키를 객체로 고친 뒤 다시 부른다"]
        case .readFailed(let detail):
            return [refusalLine(readFailed), "cc-lane: \(detail)"]
        case .writeFailed(let detail):
            return [refusalLine(writeFailed), "cc-lane: \(detail)"]
        }
    }

    static func refusalLine(_ token: String) -> String { "cc-lane: 거부: \(token)" }
}

// MARK: - feature 코어

/// 동사 하나의 결과. 종료 코드와 표준 출력·표준 오류에 낼 줄이다.
package struct FeatureCommandReport: Equatable, Sendable {
    package let exit: Int32
    package let out: [String]
    package let err: [String]
}

/// `cc-lane feature status|enable|disable` 의 판단. 정책 설정 파일 하나만 읽고 쓰며 XDG 환경을 받지 않는다.
package struct FeatureCommandCore: Sendable {
    /// 종료 코드. 0 성공, 1 거부.
    package enum Code {
        package static let success: Int32 = 0
        package static let refused: Int32 = 1
    }

    package let file: URL
    let clock: @Sendable () -> Date

    package init(file: URL, clock: @escaping @Sendable () -> Date = { Date() }) {
        self.file = file
        self.clock = clock
    }

    /// 기능 id(`auto-swap`·`auto-lending`·`profile-check`)를 기능으로 푼다.
    package static func feature(id: String) -> Feature? {
        Feature.allCases.first { $0.id == id }
    }

    /// 상태 문구.
    package static func label(_ state: FeatureState) -> String {
        switch state {
        case .on: return "켜짐"
        case .off: return "꺼짐"
        case .consentRequired: return "꺼짐(동의 필요)"
        }
    }

    /// `auto-swap`·`auto-lending`·`profile-check` 순으로 `<기능 id>: <상태>` 세 줄.
    package func status() -> FeatureCommandReport {
        let lines = Feature.allCases.map { feature in
            "\(feature.id): \(Self.label(FeatureSwitch(feature: feature, file: file).state()))"
        }
        return FeatureCommandReport(exit: Code.success, out: lines, err: [])
    }

    /// 고지 흐름을 거친 뒤, 새로 읽은 문서 하나에 (필요하면) 동의 기록과 스위치 `true` 를 함께 반영해 한 번에
    /// 되쓴다. 문서의 형태가 그 쓰기를 받을 수 없으면 묻기 전에 거절한다.
    package func enable(_ feature: Feature, input: ConfirmationInput) -> FeatureCommandReport {
        let root: JSONObject
        do throws(FeatureConfigError) {
            root = try PolicyConfigFileIO.readRoot(file)
            var probe = root
            try FeatureConsent.record(feature.notice, at: clock(), in: &probe)
            try FeatureSwitch.setEnabled(feature, true, in: &probe)
        } catch {
            return Self.refused(FeatureConfigRefusal.lines(error))
        }

        let decision = RiskConsentGate.decide(feature.notice,
                                              hasCurrent: { FeatureConsent.hasCurrent(feature.notice, in: root) },
                                              input: input)
        guard decision != .refused else {
            return Self.refused([FeatureConfigRefusal.refusalLine(RiskConsentGate.refusalToken)])
        }

        // 확인을 기다리는 사이 다른 기록자가 바꾼 키를 보존하도록 다시 읽는다.
        var updated: JSONObject
        do throws(FeatureConfigError) {
            updated = try PolicyConfigFileIO.readRoot(file)
            if decision == .accepted {
                try FeatureConsent.record(feature.notice, at: clock(), in: &updated)
            }
            try FeatureSwitch.setEnabled(feature, true, in: &updated)
            try PolicyConfigDirectory.ensure(for: file)
            try PolicyConfigFileIO.write(updated, to: file)
        } catch {
            return Self.refused(FeatureConfigRefusal.lines(error))
        }
        let state = FeatureSwitch.state(of: feature, in: updated)
        return FeatureCommandReport(exit: Code.success, out: ["\(feature.id): \(Self.label(state))"], err: [])
    }

    /// 스위치만 `false` 로 바꾼다. 동의 기록은 남긴다.
    package func disable(_ feature: Feature) -> FeatureCommandReport {
        do throws(FeatureConfigError) {
            try PolicyConfigDirectory.ensure(for: file)
            try FeatureSwitch(feature: feature, file: file).setEnabled(false)
        } catch {
            return Self.refused(FeatureConfigRefusal.lines(error))
        }
        return FeatureCommandReport(exit: Code.success, out: ["\(feature.id): \(Self.label(.off))"], err: [])
    }

    private static func refused(_ err: [String]) -> FeatureCommandReport {
        FeatureCommandReport(exit: Code.refused, out: [], err: err)
    }
}
