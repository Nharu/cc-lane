import Testing
import Foundation
@testable import CCLaneKit

/// 등록과 실행을 잇는 토큰의 생성과 형식 검사.
@Suite struct PublishAgentTokenTests {
    @Test func systemGeneratorMakesLowercaseHexOf32() {
        let token = PublishAgentToken.system()
        #expect(token.count == 32)
        #expect(token.allSatisfy { "0123456789abcdef".contains($0) })
        #expect(PublishAgentToken.isWellFormed(token))
    }

    @Test func twoGenerationsDiffer() {
        #expect(PublishAgentToken.system() != PublishAgentToken.system())
    }

    @Test func wellFormedBoundaries() {
        let valid = "0123456789abcdef0123456789abcdef"
        #expect(PublishAgentToken.isWellFormed(valid))
        #expect(!PublishAgentToken.isWellFormed(valid.uppercased()))
        #expect(!PublishAgentToken.isWellFormed(String(valid.dropLast())))
        #expect(!PublishAgentToken.isWellFormed(valid + "0"))
        #expect(!PublishAgentToken.isWellFormed(""))
        #expect(!PublishAgentToken.isWellFormed(nil))
        #expect(!PublishAgentToken.isWellFormed(" " + String(valid.dropLast())))
        #expect(!PublishAgentToken.isWellFormed(String(valid.dropLast()) + "g"))
        #expect(!PublishAgentToken.isWellFormed("-"))
    }
}
