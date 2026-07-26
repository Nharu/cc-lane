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

// 결과를 버리지 않는다 — 하네스가 실패를 삼키면 픽스처 잔해가 사용자 search-list에 남는다.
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

/// 명령을 돌리고 실패하면 시끄럽게 보고한다. 조용한 실패가 곧 잔해이므로 하네스는 침묵하지 않는다.
@discardableResult
func shRequire(_ launchPath: String, _ arguments: [String], _ what: String,
               sourceLocation: SourceLocation = #_sourceLocation) -> Int32 {
    let result = sh(launchPath, arguments)
    if result.code != 0 {
        let detail = result.err.trimmingCharacters(in: .whitespacesAndNewlines)
        Issue.record("\(what) 실패 — exit \(result.code)\(detail.isEmpty ? "" : "; \(detail)")",
                     sourceLocation: sourceLocation)
    }
    return result.code
}

/// 경로 비교의 정규화. `/var`가 `private/var` 심링크라 `mktemp -d` 픽스처 경로는 목록에서
/// `/private/var/…` 형태로 나타난다 — 양변을 같은 방식으로 해소해야 정확 일치가 성립한다.
func canonicalPath(_ path: String) -> String {
    URL(fileURLWithPath: path).resolvingSymlinksInPath().path
}

/// 사용자 user search-list에 등록된 경로 집합.
/// `security`는 각 항목을 들여쓰기 + 큰따옴표로 감싼 라인으로 내므로 먼저 벗겨야 한다.
/// 전역 개수를 세지 않는 이유: 다른 스위트·다른 프로세스가 동시에 항목을 넣고 빼면 개수는 의미를 잃는다.
func userSearchListPaths() -> Set<String> {
    let out = sh("/usr/bin/security", ["list-keychains", "-d", "user"]).out
    return Set(out.split(separator: "\n").compactMap { line -> String? in
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        let unquoted = trimmed.count >= 2 && trimmed.hasPrefix("\"") && trimmed.hasSuffix("\"")
            ? String(trimmed.dropFirst().dropLast())
            : trimmed
        return canonicalPath(unquoted)
    })
}

final class Fixture {
    let dir: String
    let keychainPath: String
    let password = "testpw"

    init() {
        dir = sh("/usr/bin/mktemp", ["-d"]).out.trimmingCharacters(in: .whitespacesAndNewlines)
        keychainPath = "\(dir)/Library/Keychains/login.keychain-db"
        shRequire("/bin/mkdir", ["-p", "\(dir)/Library/Keychains"], "픽스처 디렉토리 생성")
        shRequire("/usr/bin/security", ["create-keychain", "-p", password, keychainPath], "픽스처 keychain 생성")
        shRequire("/usr/bin/security", ["unlock-keychain", "-p", password, keychainPath], "픽스처 keychain 잠금 해제")
    }

    var env: FixtureEnv { FixtureEnv(keychainPath: keychainPath) }

    func seed(service: String, account: String, password value: String) {
        shRequire("/usr/bin/security",
                  ["add-generic-password", "-a", account, "-s", service, "-w", value, keychainPath], "슬롯 시드")
    }

    func seedHex(service: String, account: String, hex: String) {
        shRequire("/usr/bin/security",
                  ["add-generic-password", "-a", account, "-s", service, "-X", hex, keychainPath], "슬롯 시드(hex)")
    }

    func lock() { shRequire("/usr/bin/security", ["lock-keychain", keychainPath], "픽스처 keychain 잠금") }
    func unlock() {
        shRequire("/usr/bin/security", ["unlock-keychain", "-p", password, keychainPath], "픽스처 keychain 잠금 해제")
    }

    func tearDown() {
        // delete-keychain 먼저 — create-keychain이 오염한 실제 search-list를 복구한다. bare rm은 dangling 누수.
        // 삭제 실패를 확인하지 않고 디렉토리를 지우면 백킹 파일 없는 항목이 사용자 목록에 영구히 남으므로,
        // 성공했을 때만 파일을 치우고 실패는 시끄럽게 보고해 복구 가능한 상태로 남긴다.
        guard shRequire("/usr/bin/security", ["delete-keychain", keychainPath], "픽스처 keychain 삭제") == 0 else {
            return
        }
        shRequire("/bin/rm", ["-rf", dir], "픽스처 디렉토리 제거")
    }
}

func account() -> String { "lane-" + UUID().uuidString.prefix(8).lowercased() }

/// 실 keychain 픽스처를 쓰는 모든 스위트의 부모. `.serialized`가 중첩 스위트까지 재귀 적용되므로
/// `Fixture`의 임계구역(사용자 search-list 변형)이 스위트 경계를 넘어 겹치지 않는다.
/// 같은 프로세스 안의 경합만 닫는다 — 프로세스 간 동시 `swift test`는 하네스의 종료 코드 검사가
/// 복구 불가 잔해 대신 시끄러운 실패로 강등시켜 다룬다.
@Suite(.serialized) struct RealKeychainFixtureSuite {}

extension RealKeychainFixtureSuite {

@Suite struct RealSecurityKeychainTests {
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

    // 와이어 모델을 실물에 고정한다 — 이 모델이 write의 왕복 가드를 좌우하므로, 실 `find -w`가
    // 내는 형태와 어긋나면 정상 blob이 영구 거부되거나 저장 불가한 blob이 통과한다.
    @Test func wireFormMatchesRealSecurityRoundTrip() {
        let fx = Fixture(); defer { fx.tearDown() }
        let acct = account()
        let cases: [(name: String, payload: Data)] = [
            ("ascii-json", Data("{\"a\":1}".utf8)),
            ("ascii-hexlike", Data("deadbeef".utf8)),
            ("ascii-boundary", Data([0x20, 0x7E])),
            ("control-lf", Data([0x7B, 0x0A, 0x7D])),
            ("control-nul", Data([0x00, 0x7B])),
            ("high-byte", Data([0x7B, 0x80, 0x7D])),
        ]
        for (name, payload) in cases {
            let service = "wire-\(name)"
            fx.seedHex(service: service, account: acct, hex: SecurityCLIKeychain.hexEncode(payload))
            let out = sh("/usr/bin/security",
                         ["find-generic-password", "-a", acct, "-w", "-s", service, fx.keychainPath])
            var observed = Array(out.out.utf8)
            if observed.last == 0x0A { observed.removeLast() }
            #expect(observed == SecurityCLIKeychain.wire(for: payload), "와이어 형태 불일치: \(name)")
        }
    }

    // create-keychain이 실 search-list를 오염하고 delete-keychain이 복구함을 하드 실패로 감시한다.
    // 자기 경로 멤버십으로 보는 이유: 전역 개수는 병렬 실행과 합성되지 않아 거짓 신호를 낸다.
    // 양성 대조를 먼저 두어 경로 비교가 어긋나면 음성 단언이 공허하게 통과하는 일을 막는다.
    @Test func teardownRestoresUserSearchList() {
        let fx = Fixture()
        let own = canonicalPath(fx.keychainPath)
        #expect(userSearchListPaths().contains(own))
        fx.tearDown()
        #expect(!userSearchListPaths().contains(own))
    }
}

}
