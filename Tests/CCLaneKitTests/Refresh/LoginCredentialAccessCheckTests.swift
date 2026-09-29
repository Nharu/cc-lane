import Foundation
import Testing
@testable import CCLaneKit

@Suite struct LoginCredentialAccessCheckTests {
    private static let trusted = ["/Applications/Other.app", "/usr/bin/" + "security"]
    private static let appleToolPartitions = Data("teamid:ABCDE,apple-tool:,apple:".utf8)
    private static let foreignPartitions = Data("teamid:ABCDE".utf8)

    private func classify(_ applications: [String]?, _ partitions: Data?) -> LoginAccessVerdict {
        LoginKeychainAccessCheck.classify(decryptApplications: applications, partitions: partitions)
    }

    @Test func trustedReaderWithCompatiblePartitionsIsReadable() {
        #expect(classify(nil, nil) == .readable)
        #expect(classify(nil, Self.appleToolPartitions) == .readable)
        #expect(classify(Self.trusted, nil) == .readable)
        #expect(classify(Self.trusted, Self.appleToolPartitions) == .readable)
    }

    @Test func decryptListWithoutTheReaderWouldPrompt() {
        #expect(classify([], nil) == .wouldPrompt(.decryptUntrusted))
        #expect(classify(["/Applications/Other.app"], nil) == .wouldPrompt(.decryptUntrusted))
    }

    @Test func partitionsWithoutAppleToolWouldPrompt() {
        #expect(classify(Self.trusted, Self.foreignPartitions) == .wouldPrompt(.partitionExcludesAppleTool))
        #expect(classify(nil, Data()) == .wouldPrompt(.partitionExcludesAppleTool))
    }

    @Test func bothMismatchesReportDecryptFirst() {
        #expect(classify([], Self.foreignPartitions) == .wouldPrompt(.decryptUntrusted))
    }

    @Test func hexEncodedPartitionPlistIsDecoded() {
        let plist = "<plist><dict><key>Partitions</key><array><string>apple-tool:</string></array></dict></plist>"
        let hex = Data(plist.utf8).map { String(format: "%02x", $0) }.joined()
        #expect(classify(Self.trusted, Data(hex.utf8)) == .readable)
        let foreign = Data("<plist><array><string>teamid:X</string></array></plist>".utf8)
            .map { String(format: "%02X", $0) }.joined()
        #expect(classify(Self.trusted, Data(foreign.utf8)) == .wouldPrompt(.partitionExcludesAppleTool))
    }
}
