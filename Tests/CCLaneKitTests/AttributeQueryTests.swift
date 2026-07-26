import Testing
import Foundation
import Security
@testable import CCLaneKit

// 닫힌 enum이 kSecReturnData를 구조적으로 배제함을 exhaustive하게 증명한다.
@Test func attributeQueryNeverReturnsData() {
    for returning in AttributeReturn.allCases {
        let query = AttributeQuery.build(service: "svc", account: "acct",
                                         searchList: nil, returning: returning)
        #expect(query[kSecReturnData] == nil)
    }
}

// 항목 ref가 아닌 값을 넘기면 강제 캐스트로 죽지 않고 fail-closed로 거른다. keychain 불필요.
@Test func containingKeychainRejectsNonItemRef() {
    #expect(throws: KeychainError.nativeFailure(op: .locate, status: errSecInvalidItemRef)) {
        _ = try LegacyKeychainAPI.containingKeychain(ofItemRef: "x" as CFString)
    }
}
