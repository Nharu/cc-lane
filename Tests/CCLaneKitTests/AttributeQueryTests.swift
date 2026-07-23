import Testing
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
