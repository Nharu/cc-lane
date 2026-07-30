import Testing
import Foundation
@testable import CCLaneKit

// hex-or-raw 디코드 골든 벡터 — 선두 바이트로 판별이 total임을 보인다.
@Suite struct KeychainDecodeTests {
    @Test func decodesLowercaseHex() throws {
        let out = try SecurityCLIKeychain.decodeHexOrRaw(Data("7b0102ff\n".utf8))
        #expect([UInt8](out) == [0x7b, 0x01, 0x02, 0xff])
    }

    @Test func decodesUppercaseHex() throws {
        let out = try SecurityCLIKeychain.decodeHexOrRaw(Data("7B0102".utf8))
        #expect([UInt8](out) == [0x7b, 0x01, 0x02])
    }

    @Test func rawJSONStaysRaw() throws {
        let json = "{\"k\":\"v\"}"
        let out = try SecurityCLIKeychain.decodeHexOrRaw(Data((json + "\n").utf8))
        #expect(out == Data(json.utf8))
    }

    // 홀수 길이 all-hex는 hex로 디코드되지 않고 raw로 판정된다(절단 방어).
    @Test func oddLengthHexFallsBackToRaw() throws {
        let out = try SecurityCLIKeychain.decodeHexOrRaw(Data("abc".utf8))
        #expect(out == Data("abc".utf8))
    }

    // 정상 종료인데 빈 출력은 이상 — 빈 Data를 유효인 양 반환하지 않는다.
    // 전용 케이스로 라우팅되므로 securityCommandFailed의 exitCode 비영 불변식이 깨지지 않는다.
    @Test func emptyOutputOnExitZeroThrows() {
        #expect(throws: KeychainError.emptyReadResult(op: .read)) {
            _ = try SecurityCLIKeychain.decodeHexOrRaw(Data("\n".utf8))
        }
    }
}

// write 라우팅 — 라인 길이·문자셋 전제로 stdin/argv를 고른다.
@Suite struct KeychainRoutingTests {
    private let path = "/tmp/fixture/login.keychain-db"

    @Test func smallPrintableRoutesToStdin() {
        let route = SecurityCLIKeychain.routeWrite(blob: Data("{\"x\":1}".utf8),
                                                   account: "lane1", service: "svc", keychainPath: path)
        guard case .stdin = route else { Issue.record("stdin 기대"); return }
    }

    @Test func largeBlobRoutesToArgv() {
        // 3297B → 6594 hex → 라인 > 4032
        let route = SecurityCLIKeychain.routeWrite(blob: Data(repeating: 0xAB, count: 3297),
                                                   account: "lane1", service: "svc", keychainPath: path)
        guard case .argv(let args) = route else { Issue.record("argv 기대"); return }
        #expect(args.first == "add-generic-password")
        #expect(args.contains("-U"))
        #expect(args.last == path)
    }

    // account에 non-stdin-safe 문자가 있으면 라인이 짧아도 argv로 강제된다.
    @Test func nonStdinSafeAccountForcesArgv() {
        let route = SecurityCLIKeychain.routeWrite(blob: Data("{}".utf8),
                                                   account: "a\"b", service: "svc", keychainPath: path)
        guard case .argv = route else { Issue.record("argv 강제 기대"); return }
    }

    // 이 함수는 write()의 이름 가드를 거치지 않고 직접 호출될 수 있으므로 service도 자체 검사한다.
    @Test func nonStdinSafeServiceForcesArgv() {
        let route = SecurityCLIKeychain.routeWrite(blob: Data("{}".utf8),
                                                   account: "lane1", service: "a\"b", keychainPath: path)
        guard case .argv = route else { Issue.record("argv 강제 기대"); return }
    }

    // 4032 경계에서 단조롭게 stdin → argv로 넘어간다.
    @Test func routingCrossesMonotonicallyAt4032() {
        var lastStdin = -1
        var firstArgv = -1
        for n in stride(from: 1900, through: 2100, by: 1) {
            let route = SecurityCLIKeychain.routeWrite(blob: Data(repeating: 0, count: n),
                                                       account: "lane1", service: "svc", keychainPath: path)
            switch route {
            case .stdin: lastStdin = n
            case .argv where firstArgv < 0: firstArgv = n
            default: break
            }
        }
        #expect(firstArgv == lastStdin + 1)
    }
}

// 이름 가드 / stdin-safe 판별.
@Suite struct KeychainGuardTests {
    @Test func serviceGuardAcceptsSpacedName() {
        #expect(SecurityCLIKeychain.isValidService("Claude Code-credentials-78fe1aed"))
    }

    @Test func serviceGuardRejects() {
        #expect(!SecurityCLIKeychain.isValidService("bad/name"))
        #expect(!SecurityCLIKeychain.isValidService("a\"b"))
        #expect(!SecurityCLIKeychain.isValidService(""))
    }

    @Test func stdinSafeDetection() {
        #expect(SecurityCLIKeychain.isStdinSafe("/tmp/fixture/login.keychain-db"))
        #expect(!SecurityCLIKeychain.isStdinSafe("a\"b"))
        #expect(!SecurityCLIKeychain.isStdinSafe("a\\b"))
        #expect(!SecurityCLIKeychain.isStdinSafe("a\nb"))
    }
}
