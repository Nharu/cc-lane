import Foundation

/// 기능 스위치와 동의 기록 쓰기의 실패. 어느 경우에도 파일은 그대로다.
package enum FeatureConfigError: Error, Equatable, Sendable {
    /// 파일은 있으나 JSON 객체가 아니다. 되쓰면 사용자가 반쯤 고친 문서를 덮으므로 쓰지 않는다.
    case notAJSONObject
    /// 키를 보존하며 바꿔야 할 자리(`consent`, 동의 항목, 기능 항목)가 객체가 아니다. 값은 그 자리의 경로다.
    case notAnObject(String)
    case readFailed(String)
    case writeFailed(String)
}

/// 정책 설정 파일 전체의 읽기와 되쓰기. 스위치와 동의 기록이 같은 꼴로 쓴다.
///
/// 이 파일에는 기록자가 여럿이다(편집기의 사용자, 메뉴바 앱, CLI). 그래서 쓰기는 언제나 디스크에서 새로
/// 읽은 문서에서 키 하나만 바꾸고 나머지를 모두 보존해 원자적으로 되쓴다.
enum PolicyConfigFileIO {
    /// 새로 읽은 루트 객체. 파일이 없으면 빈 객체다.
    static func readRoot(_ file: URL) throws(FeatureConfigError) -> JSONObject {
        let existing: Data?
        do {
            existing = try StoreIO.readData(at: file)
        } catch {
            throw .readFailed(String(describing: error))
        }
        guard let existing else { return JSONObject() }
        guard case .object(let root)? = try? CanonJSON.parse(existing) else { throw .notAJSONObject }
        return root
    }

    static func write(_ root: JSONObject, to file: URL) throws(FeatureConfigError) {
        var bytes = CanonJSON.encode(.object(root), .pretty)
        bytes.append(0x0A)
        do {
            try StoreIO.writeAtomic(Data(bytes), to: file, permissions: .ownerReadWrite)
        } catch {
            throw .writeFailed(String(describing: error))
        }
    }

    /// 판독용 루트. 파일이 없거나 읽지 못하거나 객체가 아니면 `nil` 이다.
    static func parsedRoot(_ data: Data) -> JSONObject? {
        guard case .object(let root)? = try? CanonJSON.parse(data) else { return nil }
        return root
    }
}

/// 위험 고지와 동의가 걸린 세 기능. 원값은 설정 파일의 최상위 키다.
package enum Feature: String, CaseIterable, Sendable {
    case autoSwap
    case autoLending
    case profileCheck

    /// 켤 때 보이고 동의를 받는 고지.
    package var notice: RiskNoticeID {
        switch self {
        case .autoSwap: return .autoSwap
        case .autoLending: return .autoLending
        case .profileCheck: return .profileCheck
        }
    }

    /// 기능 id. 고지 id 와 같은 철자다.
    package var id: String { notice.rawValue }
}

/// 기능 하나의 효력 판정.
package enum FeatureState: Equatable, Sendable {
    /// 스위치가 명시적 `true` 이고 현재 판 이상의 동의가 있다.
    case on
    /// 스위치가 명시적 `true` 가 아니다.
    case off
    /// 스위치는 `true` 이지만 현재 판 이상의 동의가 없다. 효력은 꺼짐이다.
    case consentRequired
}

/// 정책 설정 파일의 최상위 기능 객체(`autoSwap`·`autoLending`·`profileCheck`) 코덱.
///
/// 해석은 「명시적 `true` 와 현재 판 동의가 함께 있을 때만 켜짐」이다 — 파일이 없거나 읽지 못하거나 객체가
/// 아니거나, 기능 키나 `enabled` 가 없거나 `true` 가 아니면(`false`, 숫자 `1` 포함) 꺼짐이다. 판독은 매번
/// 디스크에서 새로 한다.
package struct FeatureSwitch: Sendable {
    package let feature: Feature
    package let file: URL

    static let enabledKey = "enabled"
    static let laneDirectoryName = ".claude-cc"
    static let fileName = "cc-swap.config.json"

    package init(feature: Feature, file: URL) {
        self.feature = feature
        self.file = file
    }

    /// 계정 홈에서 정책 설정 파일의 위치(`<계정 홈>/.claude-cc/cc-swap.config.json`)를 낸다. 정책 설정 파일의
    /// 경로는 이 함수만 만들고, 소비자는 각자 홈에 경로 성분을 이어 붙이지 않는다.
    package static func policyConfigFile(accountHome: URL) -> URL {
        accountHome
            .appendingPathComponent(laneDirectoryName, isDirectory: true)
            .appendingPathComponent(fileName)
    }

    /// 매번 디스크에서 새로 읽는다.
    package func state() -> FeatureState {
        guard let data = try? StoreIO.readData(at: file) else { return .off }
        return Self.state(of: feature, in: data)
    }

    package func isEffective() -> Bool { state() == .on }

    /// 이미 읽은 바이트를 판정한다.
    package static func state(of feature: Feature, in data: Data) -> FeatureState {
        guard let root = PolicyConfigFileIO.parsedRoot(data) else { return .off }
        return state(of: feature, in: root)
    }

    static func state(of feature: Feature, in root: JSONObject) -> FeatureState {
        guard case .present(.object(let entry)) = root.get(feature.rawValue),
              case .present(.bool(true)) = entry.get(enabledKey)
        else { return .off }
        return FeatureConsent.hasCurrent(feature.notice, in: root) ? .on : .consentRequired
    }

    /// 기능의 `enabled` 하나만 바꾼다. 동의를 포함한 나머지 키는 보존하고, 파일이 없으면 만든다.
    package func setEnabled(_ enabled: Bool) throws(FeatureConfigError) {
        var root = try PolicyConfigFileIO.readRoot(file)
        try Self.setEnabled(feature, enabled, in: &root)
        try PolicyConfigFileIO.write(root, to: file)
    }

    /// 루트 문서에서 기능의 `enabled` 를 바꾼다. 동의 기록과 한 번의 쓰기로 묶을 때 쓴다. 기능 항목이 객체가
    /// 아니면 문서를 바꾸지 않고 던진다.
    static func setEnabled(_ feature: Feature, _ enabled: Bool,
                           in root: inout JSONObject) throws(FeatureConfigError) {
        var entry = JSONObject()
        switch root.get(feature.rawValue) {
        case .absent: break
        case .present(.object(let current)): entry = current
        case .present: throw .notAnObject(feature.rawValue)
        }
        entry.set(enabledKey, .mint(enabled))
        root.set(feature.rawValue, .object(entry))
    }
}
