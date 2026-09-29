import Darwin
import Testing
@testable import CCLaneKit

@Suite struct LoginPlaintextStorePresenceTests {
    @Test(arguments: [ENOENT, ENOTDIR])
    func pathAbsenceIsFalse(code: Int32) {
        #expect(LoginFileStatPresence.classify(errno: code) == false)
    }

    @Test(arguments: [EACCES, EIO, ELOOP, ENAMETOOLONG])
    func otherFailuresAreUnknown(code: Int32) {
        #expect(LoginFileStatPresence.classify(errno: code) == nil)
    }

    @Test func credentialsPathAppendsTheFileName() {
        #expect(loginCredentialsPath(forConfigDir: "/nonexistent/lh-fixture/a") == "/nonexistent/lh-fixture/a/.credentials.json")
        #expect(loginCredentialsPath(forConfigDir: "/nonexistent/lh-fixture/a/") == "/nonexistent/lh-fixture/a//.credentials.json")
    }
}
