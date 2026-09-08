import Foundation

/// 계정 스코프 키의 정규 목록.
///
/// **순서까지 동결 도구의 목록과 같다.** 차등 오라클이 두 구현을 같은 목록에 대해 비교하므로
/// 순서가 계약이며, 목록을 정렬하거나 집합으로 바꾸면 스냅샷의 키 삽입 순서가 달라져 복원
/// 바이트가 오라클과 갈라진다.
enum AccountKeys {
    static let canonical: [String] = [
        "oauthAccount",
        "userID",
        "claudeCodeFirstTokenDate",
        "clientDataCache",
        "additionalModelOptionsCache",
        "additionalModelCostsCache",
        "cachedGrowthBookFeatures",
        "cachedExperimentFeatures",
        "opusProMigrationComplete",
        "sonnet1m45MigrationComplete",
        "penguinModeOrgEnabled",
        "passesEligibilityCache",
        "overageCreditGrantCache",
        "groveConfigCache",
        "cachedExtraUsageDisabledReason",
        "passesUpsellSeenCount",
        "passesLastSeenRemaining",
    ]

    /// 정규 목록의 크기. 목록 자신이 아니라 별도 상수로 두는 이유는 아래 검사가 「목록이
    /// 자기 자신과 같다」는 동어반복이 되지 않게 하기 위해서다.
    static let count = 17

    /// 정규 목록이 잘 형성됐는지. 셋을 함께 본다 — 크기, 중복 없음, 그리고 **generation 계열
    /// 키가 섞이지 않았을 것**.
    ///
    /// 셋째가 여기 있는 이유: 레인 스코프 generation 키는 계정 스코프가 아니므로 리바인드와 함께
    /// 이동해선 안 되고 계정 스냅샷에 캡처되어서도 복원되어서도 안 된다. 그 분리를 산문이 아니라
    /// 목록 자신의 성질로 강제한다.
    static var isCanonicalWellFormed: Bool {
        canonical.count == count
            && Set(canonical).count == count
            && !canonical.contains(where: LaneGenerationWriter.isGenerationFamilyKey)
    }

    /// 정규 목록에 든 이름인지.
    static func contains(_ name: String) -> Bool {
        canonicalSet.contains(name)
    }

    private static let canonicalSet = Set(canonical)
}
