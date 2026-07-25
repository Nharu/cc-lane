import Testing
import Foundation
@testable import CCLaneKit

// 실-security를 격리 픽스처 keychain(out-of-tree)에 대고 돌린다. 격리는 명시적 픽스처 ref로 담보하며
// (명시적 scope가 오염된 기본 search-list를 이긴다), teardown은 delete-keychain으로 search-list를 복구한다.
// 라이브 login.keychain은 결코 건드리지 않는다.

// 픽스처 하네스는 같은 테스트 타깃의 다른 스위트(스크립트 스포너 테스트)도 재사용한다.
struct FixtureEnv: KeychainEnvironment {
    let keychainPath: String
}

@discardableResult
func sh(_ launchPath: String, _ arguments: [String], stdin: String? = nil)
    -> (code: Int32, out: String, err: String)
{
    let process = Process()
    process.executableURL = URL(fileURLWithPath: launchPath)
    process.arguments = arguments
    let outPipe = Pipe()
    let errPipe = Pipe()
    process.standardOutput = outPipe
    process.standardError = errPipe
    if stdin != nil {
        process.standardInput = Pipe()
    }
    try? process.run()
    if let stdin, let inPipe = process.standardInput as? Pipe {
        try? inPipe.fileHandleForWriting.write(contentsOf: Data(stdin.utf8))
        try? inPipe.fileHandleForWriting.close()
    }
    let out = (try? outPipe.fileHandleForReading.readToEnd()) ?? Data()
    let err = (try? errPipe.fileHandleForReading.readToEnd()) ?? Data()
    process.waitUntilExit()
    return (process.terminationStatus, String(decoding: out, as: UTF8.self), String(decoding: err, as: UTF8.self))
}

private func userSearchListCount() -> Int {
    let out = sh("/usr/bin/security", ["list-keychains", "-d", "user"]).out
    return out.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.count
}

final class Fixture {
    let dir: String
    let keychainPath: String
    let password = "testpw"

    init() {
        dir = sh("/usr/bin/mktemp", ["-d"]).out.trimmingCharacters(in: .whitespacesAndNewlines)
        keychainPath = "\(dir)/Library/Keychains/login.keychain-db"
        sh("/bin/mkdir", ["-p", "\(dir)/Library/Keychains"])
        sh("/usr/bin/security", ["create-keychain", "-p", password, keychainPath])
        sh("/usr/bin/security", ["unlock-keychain", "-p", password, keychainPath])
    }

    var env: FixtureEnv { FixtureEnv(keychainPath: keychainPath) }

    func seed(service: String, account: String, password value: String) {
        sh("/usr/bin/security", ["add-generic-password", "-a", account, "-s", service, "-w", value, keychainPath])
    }

    func seedHex(service: String, account: String, hex: String) {
        sh("/usr/bin/security", ["add-generic-password", "-a", account, "-s", service, "-X", hex, keychainPath])
    }

    func lock() { sh("/usr/bin/security", ["lock-keychain", keychainPath]) }
    func unlock() { sh("/usr/bin/security", ["unlock-keychain", "-p", password, keychainPath]) }

    func tearDown() {
        // delete-keychain 먼저 — create-keychain가 오염한 실제 search-list를 복구한다. bare rm은 dangling 누수.
        sh("/usr/bin/security", ["delete-keychain", keychainPath])
        sh("/bin/rm", ["-rf", dir])
    }
}

func account() -> String { "lane-" + UUID().uuidString.prefix(8).lowercased() }

@Suite(.serialized) struct RealSecurityKeychainTests {
    // 실 반환에서 hex-or-raw가 옳게 디코드된다(printable→raw, binary→hex).
    @Test func readsHexOrRawFromRealKeychain() async throws {
        let fx = Fixture(); defer { fx.tearDown() }
        let acct = account()
        let json = "{\"k\":\"v\"}"
        fx.seed(service: "svc-raw", account: acct, password: json)
        let bin: [UInt8] = [0x00, 0x7b, 0xff, 0x10]
        fx.seedHex(service: "svc-hex", account: acct, hex: bin.map { String(format: "%02x", $0) }.joined())

        let kc = SecurityCLIKeychain(environment: fx.env, runner: SecuritySpawn())
        #expect(try await kc.read(KeychainSlot(service: "svc-raw", account: acct)) == Data(json.utf8))
        #expect(try await kc.read(KeychainSlot(service: "svc-hex", account: acct)) == Data(bin))
    }

    @Test func lockStatusReflectsRealKeychain() async throws {
        let fx = Fixture(); defer { fx.tearDown() }
        let acct = account()
        fx.seed(service: "svc", account: acct, password: "{}")
        let kc = SecurityCLIKeychain(environment: fx.env, runner: SecuritySpawn())
        let slot = KeychainSlot(service: "svc", account: acct)
        #expect(try await kc.probeLockStatus(slot) == .unlocked)
        fx.lock()
        #expect(try await kc.probeLockStatus(slot) == .locked)
        fx.unlock()
    }

    // ref-only locate/existence는 잠긴 상태에서도 성공한다(시크릿 미복호화).
    @Test func locateWorksUnderLock() async throws {
        let fx = Fixture(); defer { fx.tearDown() }
        let acct = account()
        fx.seed(service: "svc", account: acct, password: "{}")
        let kc = SecurityCLIKeychain(environment: fx.env, runner: SecuritySpawn())
        let slot = KeychainSlot(service: "svc", account: acct)
        fx.lock()
        #expect(try await kc.entryExists(slot) == true)
        #expect(try await kc.containingKeychain(slot) == KeychainRef(path: fx.keychainPath))
        fx.unlock()
    }

    // 잠긴 keychain read는 pre-check가 spawn 전에 keychainLocked로 라우팅 — 무한 대기 없음.
    @Test func readWhenLockedRoutesToKeychainLockedPromptly() async throws {
        let fx = Fixture(); defer { fx.tearDown() }
        let acct = account()
        fx.seed(service: "svc", account: acct, password: "{}")
        let kc = SecurityCLIKeychain(environment: fx.env, runner: SecuritySpawn())
        let slot = KeychainSlot(service: "svc", account: acct)
        fx.lock()
        let start = Date()
        do {
            _ = try await kc.read(slot)
            Issue.record("keychainLocked throw가 기대됨")
        } catch let error as KeychainError {
            guard case .keychainLocked = error else {
                Issue.record("keychainLocked 기대, 실제 \(error)"); return
            }
        } catch {
            Issue.record("예상치 못한 에러 타입")
        }
        #expect(Date().timeIntervalSince(start) < 2.0)
        fx.unlock()
    }

    // 없는 슬롯 write는 생성하지 않는다.
    @Test func writeToMissingSlotDoesNotCreate() async throws {
        let fx = Fixture(); defer { fx.tearDown() }
        let acct = account()
        let kc = SecurityCLIKeychain(environment: fx.env, runner: SecuritySpawn())
        let slot = KeychainSlot(service: "svc-absent", account: acct)
        await #expect(throws: KeychainError.entryMissing(slot: slot)) {
            try await kc.write(Data("{}".utf8), to: slot)
        }
        #expect(try await kc.entryExists(slot) == false)
        let found = sh("/usr/bin/security", ["find-generic-password", "-a", acct, "-s", "svc-absent", fx.keychainPath])
        #expect(found.code != 0)
    }

    // 공백 포함 서비스명이 security -i 인용을 거쳐 정확히 round-trip 한다.
    @Test func spacedServiceNameRoundTrips() async throws {
        let fx = Fixture(); defer { fx.tearDown() }
        let acct = account()
        let service = "Claude Code-credentials-abc"
        fx.seed(service: service, account: acct, password: "{}")
        let kc = SecurityCLIKeychain(environment: fx.env, runner: SecuritySpawn())
        let slot = KeychainSlot(service: service, account: acct)
        let payload = Data("{\"tok\":\"xyz\"}".utf8)
        try await kc.write(payload, to: slot)
        #expect(try await kc.read(slot) == payload)
    }

    // 대용량 바이너리 blob은 argv 경로로 저장되고 read-back-verify를 통과하며 바이트 정확히 재현된다.
    @Test func largeBlobArgvRoundTrips() async throws {
        let fx = Fixture(); defer { fx.tearDown() }
        let acct = account()
        fx.seed(service: "svc", account: acct, password: "{}")
        let kc = SecurityCLIKeychain(environment: fx.env, runner: SecuritySpawn())
        let slot = KeychainSlot(service: "svc", account: acct)
        let payload = Data((0..<3297).map { UInt8($0 % 256) })
        try await kc.write(payload, to: slot)
        #expect(try await kc.read(slot) == payload)
    }

    // create-keychain가 실 search-list를 오염하고 delete-keychain가 복구함을 하드 실패로 감시한다.
    @Test func teardownRestoresUserSearchList() {
        let before = userSearchListCount()
        let fx = Fixture()
        let during = userSearchListCount()
        fx.tearDown()
        let after = userSearchListCount()
        #expect(during == before + 1)
        #expect(after == before)
    }
}
