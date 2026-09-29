import Darwin
import Foundation

// CC 의 평문 대체 자격 저장소가 그 자리에 있는지만 본다. 내용은 읽지 않는다.

protocol LoginPlaintextStorePresence: Sendable {
    /// 있으면 true, 없으면 false, 판단할 수 없으면 nil.
    func isPresent(forConfigDir configDir: String) -> Bool?
}

/// CC 가 평문 자격을 쓰는 자리.
func loginCredentialsPath(forConfigDir configDir: String) -> String {
    configDir + "/.credentials.json"
}

struct LoginFileStatPresence: LoginPlaintextStorePresence {
    init() {}

    func isPresent(forConfigDir configDir: String) -> Bool? {
        var info: Darwin.stat = .init()
        if stat(loginCredentialsPath(forConfigDir: configDir), &info) == 0 { return true }
        let code = errno
        return Self.classify(errno: code)
    }

    /// 실패한 조회의 errno 를 삼분한다. 경로가 없다는 뜻인 둘만 false 이고 나머지는 판단 불가다.
    static func classify(errno code: Int32) -> Bool? {
        switch code {
        case ENOENT, ENOTDIR:
            return false
        default:
            return nil
        }
    }
}
