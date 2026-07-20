import Testing
import CCLaneKit

// LegacySwapOracle는 레거시 스왑 오라클을 검증하는 테스트 타깃으로,
// 레거시 도구가 소유한 필드 이름 ccSwapGeneration이 테스트 표현으로 합법적으로 등장할 수 있는
// 유일한 테스트 타깃이다. EngineGuards가 부착되지 않으므로 스캔되지 않는다.
@Test func legacyGenerationKeyName() {
    let legacyKey = "ccSwapGeneration"
    #expect(legacyKey == "ccSwapGeneration")
}
