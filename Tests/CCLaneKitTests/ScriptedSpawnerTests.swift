import Testing
import Foundation
@testable import CCLaneKit

// 어댑터가 SpawnResult를 소비하는 fail-closed 분기를 직접 검증한다. 네이티브 pre-flight는 실물
// 픽스처 keychain으로 통과시키고 spawn만 스크립트로 바꿔, exit 코드 매핑과 read-back 재태깅이
// 실제 자격증명 경로와 같은 순서로 돌게 한다.

/// 호출 순서대로 사전 스크립트된 결과를 돌려주는 spawner. 각 스텝은 반환할 SpawnResult이거나 throw할 에러다.
private actor ScriptedSpawner: SecuritySpawner {
    enum Step: Sendable {
        case result(exitCode: Int32, stdout: Data, stderr: Data)
        case failure(KeychainError)

        static func success(_ stdout: String) -> Step {
            .result(exitCode: 0, stdout: Data(stdout.utf8), stderr: Data())
        }
    }

    private var steps: [Step]
    private(set) var calls: [(op: KeychainOp, arguments: [String], hadStdin: Bool, deadline: Duration)] = []

    init(_ steps: [Step]) { self.steps = steps }

    func run(_ op: KeychainOp, arguments: [String], stdin: Data?, deadline: Duration)
        async throws(KeychainError) -> SpawnResult
    {
        calls.append((op, arguments, stdin != nil, deadline))
        guard !steps.isEmpty else {
            // 스크립트 고갈은 테스트 설정 오류다 — 조용히 성공시키지 않는다.
            throw .securityCommandFailed(op: op, exitCode: -99, stderr: "script exhausted")
        }
        switch steps.removeFirst() {
        case .result(let exitCode, let stdout, let stderr):
            return SpawnResult(exitCode: exitCode, stdout: stdout, stderr: stderr)
        case .failure(let error):
            throw error
        }
    }
}

// 실 픽스처 keychain을 쓰므로 같은 부모 스위트에 들어간다 — 부모의 직렬화가 두 스위트의
// Fixture 임계구역이 서로 겹치지 않게 만든다.
extension RealKeychainFixtureSuite {

@Suite struct ScriptedSpawnerTests {
    /// 실 keychain에 시드된 슬롯 하나를 준비하고, spawn만 스크립트로 대체한 어댑터를 건넨다.
    private func withSeededSlot(
        _ steps: [ScriptedSpawner.Step],
        readDeadline: Duration? = nil,
        _ body: (SecurityCLIKeychain, KeychainSlot, ScriptedSpawner) async throws -> Void
    ) async rethrows {
        try await withFixture { fx in
            let acct = account()
            await fx.seed(service: "svc", account: acct, password: "{}")
            let spawner = ScriptedSpawner(steps)
            let kc = readDeadline.map {
                SecurityCLIKeychain(environment: fx.env, runner: spawner, readDeadline: $0)
            } ?? SecurityCLIKeychain(environment: fx.env, runner: spawner)
            try await body(kc, KeychainSlot(service: "svc", account: acct), spawner)
        }
    }

    // MARK: - read 분기

    @Test func readMapsItemNotFoundExitToEntryMissing() async throws {
        try await withSeededSlot([.result(exitCode: 44, stdout: Data(), stderr: Data())]) { kc, slot, spawner in
            await #expect(throws: KeychainError.entryMissing(slot: slot)) { _ = try await kc.read(slot) }
            // 제한을 따로 주지 않은 저장소의 읽기.
            #expect(await spawner.calls.map(\.deadline) == [.seconds(2)])
        }
    }

    @Test func readMapsOtherExitToSecurityCommandFailed() async throws {
        try await withSeededSlot([.result(exitCode: 1, stdout: Data(), stderr: Data("boom".utf8))]) { kc, slot, _ in
            do {
                _ = try await kc.read(slot)
                Issue.record("securityCommandFailed 기대")
            } catch let error as KeychainError {
                guard case .securityCommandFailed(let op, let code, let stderr) = error else {
                    Issue.record("securityCommandFailed 기대, 실제 \(error)"); return
                }
                #expect(op == .read)
                #expect(code == 1)
                #expect(stderr == "boom")
            }
        }
    }

    // 정상 종료인데 출력이 비면 전용 케이스로 라우팅된다 — securityCommandFailed로 새지 않는다.
    @Test func readMapsEmptyOutputToEmptyReadResult() async throws {
        try await withSeededSlot([.success("")]) { kc, slot, _ in
            await #expect(throws: KeychainError.emptyReadResult(op: .read)) { _ = try await kc.read(slot) }
        }
    }

    @Test func readPropagatesTimeout() async throws {
        let timeout = KeychainError.timedOut(op: .read, budget: .seconds(2))
        try await withSeededSlot([.failure(timeout)]) { kc, slot, _ in
            await #expect(throws: timeout) { _ = try await kc.read(slot) }
        }
    }

    // MARK: - write 분기

    @Test func writeMapsNonZeroExitToSecurityCommandFailed() async throws {
        try await withSeededSlot([.result(exitCode: 1, stdout: Data(), stderr: Data("denied".utf8))]) { kc, slot, spawner in
            do {
                try await kc.write(Data("{\"v\":1}".utf8), to: slot)
                Issue.record("securityCommandFailed 기대")
            } catch let error as KeychainError {
                guard case .securityCommandFailed(let op, let code, _) = error else {
                    Issue.record("securityCommandFailed 기대, 실제 \(error)"); return
                }
                #expect(op == .write)
                #expect(code == 1)
            }
            // write spawn 1회에서 끝난다 — 실패한 write 뒤에 read-back을 돌지 않는다.
            #expect(await spawner.calls.count == 1)
        }
    }

    @Test func writeSucceedsWhenReadBackMatches() async throws {
        let payload = Data("{\"v\":1}".utf8)
        let hex = SecurityCLIKeychain.hexEncode(payload)
        try await withSeededSlot([.success(""), .success(hex + "\n"), .success(hex + "\n")],
                                 readDeadline: .seconds(5)) { kc, slot, spawner in
            try await kc.write(payload, to: slot)
            let calls = await spawner.calls
            #expect(calls.count == 2)          // write + read-back
            #expect(calls[0].op == .write)
            #expect(calls[1].op == .read)
            // 읽기 제한은 읽기와 되읽기에만 걸리고 쓰기의 제한은 그대로다.
            _ = try await kc.read(slot)
            #expect(await spawner.calls.map(\.deadline) == [.seconds(2), .seconds(5), .seconds(5)])
        }
    }

    @Test func writeDetectsReadBackByteMismatch() async throws {
        let payload = Data("{\"v\":1}".utf8)
        let other = SecurityCLIKeychain.hexEncode(Data("{\"v\":2}".utf8))
        try await withSeededSlot([.success(""), .success(other + "\n")]) { kc, slot, _ in
            await #expect(throws: KeychainError.writeVerifyMismatch(slot: slot)) {
                try await kc.write(payload, to: slot)
            }
        }
    }

    // MARK: - read-back 실패의 op 재태깅

    // write가 커밋된 뒤 read-back만 막히면, op을 실은 케이스는 write 쪽으로 옮겨 보고된다.
    @Test func readBackTimeoutIsRetaggedToWrite() async throws {
        let steps: [ScriptedSpawner.Step] = [.success(""), .failure(.timedOut(op: .read, budget: .seconds(2)))]
        try await withSeededSlot(steps) { kc, slot, _ in
            await #expect(throws: KeychainError.timedOut(op: .write, budget: .seconds(2))) {
                try await kc.write(Data("{}".utf8), to: slot)
            }
        }
    }

    // op만 보면 스크립트 고갈(-99)로도 통과하므로 exitCode·stderr 보존까지 함께 단언한다.
    // 비어있지 않은 stderr를 주입해야 그 단언이 공허해지지 않는다.
    @Test func readBackCommandFailureIsRetaggedToWrite() async throws {
        let steps: [ScriptedSpawner.Step] = [
            .success(""),
            .result(exitCode: 1, stdout: Data(), stderr: Data("boom".utf8)),
        ]
        try await withSeededSlot(steps) { kc, slot, _ in
            do {
                try await kc.write(Data("{}".utf8), to: slot)
                Issue.record("securityCommandFailed 기대")
            } catch let error as KeychainError {
                guard case .securityCommandFailed(let op, let code, let stderr) = error else {
                    Issue.record("securityCommandFailed 기대, 실제 \(error)"); return
                }
                #expect(op == .write)
                #expect(code == 1)
                #expect(stderr == "boom")
            }
        }
    }

    // MARK: - write 경로의 fail-closed 분기

    // spawn 자체가 던지면 store는 손대지 않은 상태이므로 read-back을 시도하지 않는다.
    @Test func writeSpawnFailurePropagatesWithoutReadBack() async throws {
        let timeout = KeychainError.timedOut(op: .write, budget: .seconds(2))
        try await withSeededSlot([.failure(timeout)]) { kc, slot, spawner in
            await #expect(throws: timeout) { try await kc.write(Data("{}".utf8), to: slot) }
            #expect(await spawner.calls.count == 1)
        }
    }

    // 이름 가드는 어댑터 진입 즉시 걸러 어떤 spawn도 일으키지 않는다.
    @Test func invalidServiceRejectedBeforeAnySpawn() async throws {
        try await withSeededSlot([]) { kc, _, spawner in
            let bad = KeychainSlot(service: "bad/name", account: "lane1")
            await #expect(throws: KeychainError.serviceNameRejected(service: "bad/name")) {
                try await kc.write(Data("{}".utf8), to: bad)
            }
            #expect(await spawner.calls.count == 0)
        }
    }

    // 왕복 불가 blob은 모든 I/O 이전에 거부된다 — 기존 저장값을 파괴할 기회 자체가 없다.
    @Test func degenerateBlobRejectedBeforeAnySpawn() async throws {
        try await withSeededSlot([]) { kc, slot, spawner in
            await #expect(throws: KeychainError.blobRejected(slot: slot)) {
                try await kc.write(Data(), to: slot)                       // 빈 blob
            }
            await #expect(throws: KeychainError.blobRejected(slot: slot)) {
                try await kc.write(Data("deadbeef".utf8), to: slot)        // 짝수 길이 전부-hex
            }
            #expect(await spawner.calls.count == 0)
        }
    }

    // 왕복 가드가 pre-flight보다 앞이라는 순서를 고정한다. 시드 안 된 슬롯을 쓰므로 가드가 뒤로
    // 밀리면 entryMissing이 돌아온다 — blobRejected 단언이 곧 버킷 배정(순수 입력 가드)의 고정이며,
    // 퇴화 blob 탐침이 슬롯 존재 여부를 알 수 없다는 성질도 함께 고정한다.
    @Test func degenerateBlobRejectedBeforeMissingSlotPreflight() async throws {
        try await withSeededSlot([]) { kc, slot, spawner in
            let absent = KeychainSlot(service: "svc-absent", account: slot.account)
            await #expect(throws: KeychainError.blobRejected(slot: absent)) {
                try await kc.write(Data(), to: absent)
            }
            #expect(await spawner.calls.count == 0)
        }
    }

    @Test func readBackEmptyResultIsRetaggedToWrite() async throws {
        try await withSeededSlot([.success(""), .success("")]) { kc, slot, _ in
            await #expect(throws: KeychainError.emptyReadResult(op: .write)) {
                try await kc.write(Data("{}".utf8), to: slot)
            }
        }
    }

    // op이 없는 케이스는 재태깅 대상이 아니라 그대로 전파된다.
    @Test func readBackEntryMissingPropagatesUnchanged() async throws {
        let steps: [ScriptedSpawner.Step] = [.success(""), .result(exitCode: 44, stdout: Data(), stderr: Data())]
        try await withSeededSlot(steps) { kc, slot, _ in
            await #expect(throws: KeychainError.entryMissing(slot: slot)) {
                try await kc.write(Data("{}".utf8), to: slot)
            }
        }
    }

    // MARK: - 라우팅이 실제 spawn 인자에 반영되는지

    // 큰 blob은 argv 경로를 타므로 stdin 없이 add-generic-password 인자가 그대로 전달된다.
    @Test func largeBlobDrivesArgvSpawn() async throws {
        let payload = Data(repeating: 0xAB, count: 3297)
        let hex = SecurityCLIKeychain.hexEncode(payload)
        try await withSeededSlot([.success(""), .success(hex + "\n")]) { kc, slot, spawner in
            try await kc.write(payload, to: slot)
            let calls = await spawner.calls
            #expect(calls[0].hadStdin == false)
            #expect(calls[0].arguments.first == "add-generic-password")
        }
    }

    // 작은 blob은 stdin 경로를 타므로 인자는 -i 하나뿐이다.
    @Test func smallBlobDrivesStdinSpawn() async throws {
        let payload = Data("{\"v\":1}".utf8)
        let hex = SecurityCLIKeychain.hexEncode(payload)
        try await withSeededSlot([.success(""), .success(hex + "\n")]) { kc, slot, spawner in
            try await kc.write(payload, to: slot)
            let calls = await spawner.calls
            #expect(calls[0].hadStdin == true)
            #expect(calls[0].arguments == ["-i"])
        }
    }

    // MARK: - createItem 의 read-back

    // 생성 spawn 이 exit 0 이어도 read-back 바이트가 다르면 성공을 주장하지 않는다. spawn 은 스크립트라
    // 실제로 만들지 않으므로, read-back 의 pre-flight 가 찾을 항목을 픽스처에 미리 둔다.
    @Test func createItemDetectsReadBackByteMismatch() async throws {
        let payload = Data(repeating: 0xAB, count: 3297)   // argv 경로를 타게 해 인자를 관측한다
        let other = SecurityCLIKeychain.hexEncode(Data("{\"v\":2}".utf8))
        await withFixture { fx in
            let acct = account()
            let service = "Claude Code-credentials-acct-scripted"
            await fx.seed(service: service, account: acct, password: "{}")
            let spawner = ScriptedSpawner([.success(""), .success(other + "\n")])
            let kc = SecurityCLIKeychain(environment: fx.env, runner: spawner)
            let slot = KeychainSlot(service: service, account: acct)
            await #expect(throws: KeychainError.writeVerifyMismatch(slot: slot)) {
                try await kc.createItem(payload, at: slot)
            }
            let calls = await spawner.calls
            #expect(calls.count == 2)          // 생성 + read-back
            #expect(calls[0].op == .write)
            #expect(!calls[0].arguments.contains("-U"))
            #expect(calls[1].op == .read)
        }
    }
}

}

// 생성 경로 중 픽스처 keychain 없이 확인할 수 있는 부분 — 인자 구성과 spawn 이전의 거부.
@Suite struct ScriptedSpawnerCreateTests {
    private let vaultService = "Claude Code-credentials-acct-work"

    // 생성 라인과 argv 는 `-U` 를 싣지 않고 vault 서비스명을 그대로 싣는다. write 의 라인은 여전히 `-U` 를 싣는다.
    @Test func createRouteOmitsUpdateFlagAndCarriesVaultService() {
        let small = SecurityCLIKeychain.routeWrite(blob: Data("{}".utf8), account: "lane1", service: vaultService,
                                                   keychainPath: "/k", update: false)
        guard case .stdin(let line) = small else { Issue.record("stdin 경로 기대"); return }
        #expect(line.hasPrefix("add-generic-password -a "))
        #expect(!line.contains(" -U "))
        #expect(line.contains("-s \"\(vaultService)\""))

        let large = SecurityCLIKeychain.routeWrite(blob: Data(repeating: 0xAB, count: 3297), account: "lane1",
                                                   service: vaultService, keychainPath: "/k", update: false)
        guard case .argv(let arguments) = large else { Issue.record("argv 경로 기대"); return }
        #expect(!arguments.contains("-U"))
        #expect(arguments[arguments.firstIndex(of: "-s")! + 1] == vaultService)

        let update = SecurityCLIKeychain.routeWrite(blob: Data("{}".utf8), account: "lane1", service: vaultService,
                                                    keychainPath: "/k")
        guard case .stdin(let updateLine) = update else { Issue.record("stdin 경로 기대"); return }
        #expect(updateLine.hasPrefix("add-generic-password -U "))
    }

    // vault 값역 밖 — 라이브 레인 슬롯 — 은 keychain 을 열기도 전에 거부되어 spawn 이 없다.
    @Test func createRejectsNonVaultSlotWithoutSpawn() async {
        let spawner = ScriptedSpawner([])
        let kc = SecurityCLIKeychain(environment: FixtureEnv(keychainPath: "/nonexistent/never-opened.keychain-db"),
                                     runner: spawner)
        let live = KeychainSlot(service: "Claude Code-credentials", account: "lane1")
        await #expect(throws: KeychainError.serviceNameRejected(service: "Claude Code-credentials")) {
            try await kc.createItem(Data("{}".utf8), at: live)
        }
        #expect(await spawner.calls.count == 0)
    }
}
