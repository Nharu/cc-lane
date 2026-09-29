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
// stdin: 현재 이 인자를 넘기는 호출자가 없다. 따라서 아래 stdin 분기는 한 번도 실행된 적이
// 없고 동작이 검증된 적도 없다 — 지원되는 경로로 신뢰하지 말 것. 시그니처 정리는 별도 과제다.
//
// 실행·배출·종료 대기를 전용 `Thread`로 옮긴다. 이 대기가 협력 워커 위에서 돌면 협력 풀 폭 1
// 실행에서 같은 프로세스의 무관한 벽시계 테스트가 굶어 빨개진다.
func sh(_ launchPath: String, _ arguments: [String], stdin: String? = nil) async
    -> (code: Int32, out: String, err: String)
{
    await OffPool.runNonThrowing("cc-lane.test.sh") { shBlocking(launchPath, arguments, stdin: stdin) }
}

/// 끝날 때까지 동기 blocking 하므로 **협력 스레드풀의 워커에서 부르지 않는다.** 테스트는 `sh`를 쓴다.
private func shBlocking(_ launchPath: String, _ arguments: [String], stdin: String?)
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
               sourceLocation: SourceLocation = #_sourceLocation) async -> Int32 {
    let result = await sh(launchPath, arguments)
    if result.code != 0 {
        let detail = result.err.trimmingCharacters(in: .whitespacesAndNewlines)
        Issue.record("\(what) 실패 — exit \(result.code)\(detail.isEmpty ? "" : "; \(detail)")",
                     sourceLocation: sourceLocation)
    }
    return result.code
}

/// 경로 비교의 정규화. `/var`가 `private/var` 심링크라 `mktemp -d` 픽스처 경로는 목록에서
/// `/private/var/…` 형태로 나타난다 — 양변을 같은 방식으로 해소해야 정확 일치가 성립한다.
/// `resolvingSymlinksInPath()`의 `/private` 접두 제거는 해소 결과가 실존 파일일 때만 일어나므로
/// 여기에 기대면 안 된다. 백킹 파일이 있을 때는 두 철자가 한 점으로 모이지만 파일이 사라지는
/// 순간 갈라지므로, teardown 뒤에 남은 항목은 `mktemp` 철자에서 온 자기 경로와 절대 일치하지
/// 않는다 — 간헐적 불일치가 아니라 상시 불일치다. 접두 제거를 존재와 무관하게 직접 수행한다.
func canonicalPath(_ path: String) -> String {
    let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    return resolved.hasPrefix("/private/") ? String(resolved.dropFirst("/private".count)) : resolved
}

/// 사용자 user search-list에 등록된 경로 집합.
/// `security`는 각 항목을 들여쓰기 + 큰따옴표로 감싼 라인으로 내므로 먼저 벗겨야 한다.
/// 전역 개수를 세지 않는 이유: 다른 스위트·다른 프로세스가 동시에 항목을 넣고 빼면 개수는 의미를 잃는다.
func userSearchListPaths() async -> Set<String> {
    let out = await sh("/usr/bin/security", ["list-keychains", "-d", "user"]).out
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

    private init(dir: String) {
        self.dir = dir
        // 파일 이름을 `login` 으로 두지 않는다. 이름이 `login.keychain(-db)` 이면 디렉터리가 어디든
        // `create-keychain -p` 직후 같은 비밀번호의 `unlock-keychain` 이 "user name or passphrase
        // ... not correct"(exit 51)로 거부된다 — 다른 이름은 같은 순서가 통과한다(대화형 셸에서도
        // 동일하게 재현). 어댑터는 경로를 주입으로만 받으므로 이름은 동작에 하중을 지지 않는다.
        keychainPath = "\(dir)/Library/Keychains/fixture.keychain-db"
    }

    static func make() async -> Fixture {
        // shRequire는 명령을 다시 실행하므로 여기서는 쓸 수 없다(임시 디렉토리가 두 개 생긴다).
        // 대신 한 번 실행한 결과를 직접 판정한다 — 종료 코드와 출력 비어있음을 함께 본다.
        let made = await sh("/usr/bin/mktemp", ["-d"])
        let dir = made.out.trimmingCharacters(in: .whitespacesAndNewlines)
        if made.code != 0 || dir.isEmpty {
            let detail = made.err.trimmingCharacters(in: .whitespacesAndNewlines)
            Issue.record("픽스처 임시 디렉토리 생성 실패 — exit \(made.code)\(detail.isEmpty ? "" : "; \(detail)")")
        }
        let fixture = Fixture(dir: dir)
        await shRequire("/bin/mkdir", ["-p", "\(dir)/Library/Keychains"], "픽스처 디렉토리 생성")
        await shRequire("/usr/bin/security", ["create-keychain", "-p", fixture.password, fixture.keychainPath],
                        "픽스처 keychain 생성")
        await shRequire("/usr/bin/security", ["unlock-keychain", "-p", fixture.password, fixture.keychainPath],
                        "픽스처 keychain 잠금 해제")
        return fixture
    }

    var env: FixtureEnv { FixtureEnv(keychainPath: keychainPath) }

    func seed(service: String, account: String, password value: String) async {
        await shRequire("/usr/bin/security",
                        ["add-generic-password", "-a", account, "-s", service, "-w", value, keychainPath], "슬롯 시드")
    }

    func seedHex(service: String, account: String, hex: String) async {
        await shRequire("/usr/bin/security",
                        ["add-generic-password", "-a", account, "-s", service, "-X", hex, keychainPath], "슬롯 시드(hex)")
    }

    func lock() async { await shRequire("/usr/bin/security", ["lock-keychain", keychainPath], "픽스처 keychain 잠금") }
    func unlock() async {
        await shRequire("/usr/bin/security", ["unlock-keychain", "-p", password, keychainPath], "픽스처 keychain 잠금 해제")
    }

    func tearDown() async {
        // delete-keychain 먼저 — create-keychain이 오염한 실제 search-list를 복구한다. bare rm은 dangling 누수.
        // 삭제 실패를 확인하지 않고 디렉토리를 지우면 백킹 파일 없는 항목이 사용자 목록에 영구히 남으므로,
        // 성공했을 때만 파일을 치우고 실패는 시끄럽게 보고해 복구 가능한 상태로 남긴다.
        guard await shRequire("/usr/bin/security", ["delete-keychain", keychainPath], "픽스처 keychain 삭제") == 0 else {
            return
        }
        await shRequire("/bin/rm", ["-rf", dir], "픽스처 디렉토리 제거")
    }
}

/// 픽스처를 만들고, 본문이 돌아오든 던지든 끝난 뒤 걷는다.
///
/// `defer`는 `await`할 수 없어 걷기를 기다리지 못한다. 부모 스위트의 직렬화는 걷기가 다음 테스트의
/// 픽스처 생성 전에 끝나 있어야 성립하므로, 걷기를 기다리는 이 형태로 감싼다.
func withFixture<T>(_ body: (Fixture) async throws -> T) async rethrows -> T {
    let fixture = await Fixture.make()
    do {
        let value = try await body(fixture)
        await fixture.tearDown()
        return value
    } catch {
        await fixture.tearDown()
        throw error
    }
}

func account() -> String { "lane-" + UUID().uuidString.prefix(8).lowercased() }

/// 실 keychain 픽스처를 쓰는 모든 스위트의 부모. `.serialized`가 중첩 스위트까지 재귀 적용되므로
/// `Fixture`의 임계구역(사용자 search-list 변형)이 스위트 경계를 넘어 겹치지 않는다.
/// 닫는 것은 같은 프로세스 안의 경합뿐이며, 프로세스 간 동시 `swift test`는 닫지 못한다 —
/// 두 프로세스가 서로의 search-list 갱신을 덮어쓰면 양쪽 delete-keychain이 각자 관점에서
/// 성공해 모두 exit 0을 내므로, 종료 코드 검사에 걸리지 않은 채 항목만 남을 수 있다.
@Suite(.serialized) struct RealKeychainFixtureSuite {}

extension RealKeychainFixtureSuite {

@Suite struct RealSecurityKeychainTests {
    // 실 반환에서 hex-or-raw가 옳게 디코드된다(printable→raw, binary→hex).
    @Test func readsHexOrRawFromRealKeychain() async throws {
        try await withFixture { fx async throws in
            let acct = account()
            let json = "{\"k\":\"v\"}"
            await fx.seed(service: "svc-raw", account: acct, password: json)
            let bin: [UInt8] = [0x00, 0x7b, 0xff, 0x10]
            await fx.seedHex(service: "svc-hex", account: acct, hex: bin.map { String(format: "%02x", $0) }.joined())

            let kc = SecurityCLIKeychain(environment: fx.env, runner: SecuritySpawn())
            #expect(try await kc.read(KeychainSlot(service: "svc-raw", account: acct)) == Data(json.utf8))
            #expect(try await kc.read(KeychainSlot(service: "svc-hex", account: acct)) == Data(bin))
        }
    }

    @Test func lockStatusReflectsRealKeychain() async throws {
        try await withFixture { fx async throws in
            let acct = account()
            await fx.seed(service: "svc", account: acct, password: "{}")
            let kc = SecurityCLIKeychain(environment: fx.env, runner: SecuritySpawn())
            let slot = KeychainSlot(service: "svc", account: acct)
            #expect(try await kc.probeLockStatus(slot) == .unlocked)
            await fx.lock()
            #expect(try await kc.probeLockStatus(slot) == .locked)
            await fx.unlock()
        }
    }

    // ref-only locate/existence는 잠긴 상태에서도 성공한다(시크릿 미복호화).
    @Test func locateWorksUnderLock() async throws {
        try await withFixture { fx async throws in
            let acct = account()
            await fx.seed(service: "svc", account: acct, password: "{}")
            let kc = SecurityCLIKeychain(environment: fx.env, runner: SecuritySpawn())
            let slot = KeychainSlot(service: "svc", account: acct)
            await fx.lock()
            #expect(try await kc.entryExists(slot) == true)
            #expect(try await kc.containingKeychain(slot) == KeychainRef(path: fx.keychainPath))
            await fx.unlock()
        }
    }

    // 잠긴 keychain read는 pre-check가 spawn 전에 keychainLocked로 라우팅 — 무한 대기 없음.
    @Test func readWhenLockedRoutesToKeychainLockedPromptly() async throws {
        await withFixture { fx in
            let acct = account()
            await fx.seed(service: "svc", account: acct, password: "{}")
            let kc = SecurityCLIKeychain(environment: fx.env, runner: SecuritySpawn())
            let slot = KeychainSlot(service: "svc", account: acct)
            await fx.lock()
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
            await fx.unlock()
        }
    }

    // 없는 슬롯 write는 생성하지 않는다.
    @Test func writeToMissingSlotDoesNotCreate() async throws {
        try await withFixture { fx async throws in
            let acct = account()
            let kc = SecurityCLIKeychain(environment: fx.env, runner: SecuritySpawn())
            let slot = KeychainSlot(service: "svc-absent", account: acct)
            await #expect(throws: KeychainError.entryMissing(slot: slot)) {
                try await kc.write(Data("{}".utf8), to: slot)
            }
            #expect(try await kc.entryExists(slot) == false)
            let found = await sh("/usr/bin/security",
                                 ["find-generic-password", "-a", acct, "-s", "svc-absent", fx.keychainPath])
            #expect(found.code != 0)
        }
    }

    // 공백 포함 서비스명이 security -i 인용을 거쳐 정확히 round-trip 한다.
    @Test func spacedServiceNameRoundTrips() async throws {
        try await withFixture { fx async throws in
            let acct = account()
            let service = "Claude Code-credentials-abc"
            await fx.seed(service: service, account: acct, password: "{}")
            let kc = SecurityCLIKeychain(environment: fx.env, runner: SecuritySpawn())
            let slot = KeychainSlot(service: service, account: acct)
            let payload = Data("{\"tok\":\"xyz\"}".utf8)
            try await kc.write(payload, to: slot)
            #expect(try await kc.read(slot) == payload)
        }
    }

    // 대용량 바이너리 blob은 argv 경로로 저장되고 read-back-verify를 통과하며 바이트 정확히 재현된다.
    @Test func largeBlobArgvRoundTrips() async throws {
        try await withFixture { fx async throws in
            let acct = account()
            await fx.seed(service: "svc", account: acct, password: "{}")
            let kc = SecurityCLIKeychain(environment: fx.env, runner: SecuritySpawn())
            let slot = KeychainSlot(service: "svc", account: acct)
            let payload = Data((0..<3297).map { UInt8($0 % 256) })
            try await kc.write(payload, to: slot)
            #expect(try await kc.read(slot) == payload)
        }
    }

    // 와이어 모델을 실물에 고정한다 — 이 모델이 write의 왕복 가드를 좌우하므로, 실 `find -w`가
    // 내는 형태와 어긋나면 정상 blob이 영구 거부되거나 저장 불가한 blob이 통과한다.
    @Test func wireFormMatchesRealSecurityRoundTrip() async {
        await withFixture { fx in
            let acct = account()
            let cases: [(name: String, payload: Data)] = [
                ("ascii-json", Data("{\"a\":1}".utf8)),
                ("ascii-hexlike", Data("deadbeef".utf8)),
                ("ascii-boundary", Data([0x20, 0x7E])),
                ("control-lf", Data([0x7B, 0x0A, 0x7D])),
                ("control-nul", Data([0x00, 0x7B])),
                ("control-del", Data([0x7B, 0x7F])),
                ("high-byte", Data([0x7B, 0x80, 0x7D])),
            ]
            for (name, payload) in cases {
                let service = "wire-\(name)"
                await fx.seedHex(service: service, account: acct, hex: SecurityCLIKeychain.hexEncode(payload))
                let out = await sh("/usr/bin/security",
                                   ["find-generic-password", "-a", acct, "-w", "-s", service, fx.keychainPath])
                var observed = Array(out.out.utf8)
                if observed.last == 0x0A { observed.removeLast() }
                #expect(observed == SecurityCLIKeychain.wire(for: payload), "와이어 형태 불일치: \(name)")
            }
        }
    }

    // create-keychain이 실 search-list를 오염했다면 delete-keychain이 복구함을 하드 실패로 감시한다.
    // 오염 자체는 이름에 따라 갈린다 — macOS 26.6 에서 `login.keychain(-db)` 이름은 search-list 에
    // 올라가고 다른 이름은 올라가지 않는다. 픽스처는 `login` 이 아닌 이름을 쓰므로(Fixture.init
    // 참조) 등록을 양성 대조로 단언하지 않고, 등록이 일어났다면 그 델타가 픽스처 항목 하나뿐인지만 본다.
    // 판정을 둘로 나눈다. 자기 경로 멤버십은 무엇이 잘못됐는지 이름을 대주고(진단성), 전후 집합
    // 동등은 누수 항목을 이름 지을 필요가 없어 철자·정규화에 전혀 기대지 않는다(견고성).
    // 후자가 없으면 판정이 경로 철자 하나에 매달리고, 그 철자는 백킹 파일이 사라진 뒤 항상
    // 어긋난다. 집합 동등은 두 delete-keychain이 모두 exit 0을 내며 항목을 남기는 갈래를 잡는
    // 유일한 형태이기도 하다. 부모 스위트가 같은 프로세스의 경합은 직렬화하지만, 프로세스 간
    // 동시 `swift test`는 집합 동등을 거짓 실패시킬 수 있다 — 거짓 통과보다 안전한 방향이라 둔다.
    @Test func teardownRestoresUserSearchList() async {
        let before = await userSearchListPaths()
        let fx = await Fixture.make()
        let own = canonicalPath(fx.keychainPath)
        let during = await userSearchListPaths()
        #expect(during == before || during == before.union([own]))   // 델타는 픽스처 항목 하나 이하
        await fx.tearDown()
        let after = await userSearchListPaths()
        #expect(!after.contains(own))
        #expect(after == before)                         // 이름 짓지 않는 판정: 무엇이 남든 잡는다
    }
}

}
