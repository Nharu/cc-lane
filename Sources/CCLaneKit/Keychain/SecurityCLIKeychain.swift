import Foundation
import Security

// 프로덕션 어댑터의 오케스트레이션. security는 정확히 두 곳 — read fetch, write store — 에서만 spawn하며
// (시크릿 바이트 이동 전용), 나머지 질문(존재?·잠김?·어느 keychain?)은 in-process로 프롬프트 없이 답한다.
// 가변 상태가 없는 Sendable struct다.
internal struct SecurityCLIKeychain: KeychainStore {
    private let environment: KeychainEnvironment
    private let runner: SecuritySpawner

    internal init(environment: KeychainEnvironment, runner: SecuritySpawner) {
        self.environment = environment
        self.runner = runner
    }

    private static let deadline: Duration = .seconds(2)
    static let maxStdinLine = 4032   // stdin 라인이 4096에서 절단되어 성공 저장되는 최악 모드를 피하는 여유

    // MARK: - KeychainStore

    func read(_ slot: KeychainSlot) async throws(KeychainError) -> Data {
        try preflight(slot)
        let arguments = ["find-generic-password", "-a", slot.account, "-w", "-s", slot.service, environment.keychainPath]
        let result = try await runner.run(.read, arguments: arguments, stdin: nil, deadline: Self.deadline)
        switch result.exitCode {
        case 0:
            return try Self.decodeHexOrRaw(result.stdout)
        case 44:
            throw .entryMissing(slot: slot)
        default:
            throw .securityCommandFailed(op: .read, exitCode: result.exitCode,
                                         stderr: String(decoding: result.stderr, as: UTF8.self))
        }
    }

    func write(_ blob: Data, to slot: KeychainSlot) async throws(KeychainError) {
        // 1. 이름 가드(무 I/O) — 이스케이프가 아니라 거부.
        guard Self.isValidService(slot.service) else {
            throw .serviceNameRejected(service: slot.service)
        }
        // 2. pre-flight — 존재 + 잠금, spawn 없음.
        try preflight(slot)
        // 3. 정확한 바이트 라인 구성 후 전제로 라우팅(read-back 아님).
        let result: SpawnResult
        switch Self.routeWrite(blob: blob, account: slot.account, service: slot.service,
                               keychainPath: environment.keychainPath) {
        case .stdin(let line):
            // stdin 경로 — 정확한 바이트를 자식 stdin에.
            result = try await runner.run(.write, arguments: ["-i"], stdin: Data(line.utf8), deadline: Self.deadline)
        case .argv(let arguments):
            // argv 폴백(필수) — 따옴표·-i 없음, 라인버퍼 절단 없음. 의심되면 이쪽으로 편향.
            result = try await runner.run(.write, arguments: arguments, stdin: nil, deadline: Self.deadline)
        }
        // 4. exit 처리.
        guard result.exitCode == 0 else {
            throw .securityCommandFailed(op: .write, exitCode: result.exitCode,
                                         stderr: String(decoding: result.stderr, as: UTF8.self))
        }
        // 5. read-back verify — exit 0으로 store는 이미 커밋됐으나 exit 0만으로 성공을 주장하지 않는다.
        try await readBackVerify(blob, slot: slot)
    }

    func entryExists(_ slot: KeychainSlot) async throws(KeychainError) -> Bool {
        let keychain = try openKeychain()
        return try locate(slot, in: keychain) != nil
    }

    func probeLockStatus(_ slot: KeychainSlot) async throws(KeychainError) -> KeychainLockStatus {
        let keychain = try openKeychain()
        guard let ref = try locate(slot, in: keychain) else {
            throw .entryMissing(slot: slot)
        }
        let holder = try LegacyKeychainAPI.containingKeychain(ofItemRef: ref)
        return try LegacyKeychainAPI.isUnlocked(holder) ? .unlocked : .locked
    }

    func containingKeychain(_ slot: KeychainSlot) async throws(KeychainError) -> KeychainRef {
        let keychain = try openKeychain()
        guard let ref = try locate(slot, in: keychain) else {
            throw .entryMissing(slot: slot)
        }
        // holder를 실제로 발견하되(가정이 아닌 검증), 경로 문자열의 SOT는 주입값이다.
        _ = try LegacyKeychainAPI.containingKeychain(ofItemRef: ref)
        return KeychainRef(path: environment.keychainPath)
    }

    // MARK: - 단일 네이티브 pre-flight (§4 — spawn 0으로 두 위험을 닫는다)

    // ref-only locate(못 찾으면 entryMissing) → holder 발견 → 잠금 사전점검(잠김이면 keychainLocked).
    // 잠긴 keychain 대상 spawn과 없는 항목의 라이브 생성을 자식 이전에 모두 막는다.
    private func preflight(_ slot: KeychainSlot) throws(KeychainError) {
        let keychain = try openKeychain()
        guard let ref = try locate(slot, in: keychain) else {
            throw .entryMissing(slot: slot)
        }
        let holder = try LegacyKeychainAPI.containingKeychain(ofItemRef: ref)
        if try !LegacyKeychainAPI.isUnlocked(holder) {
            throw .keychainLocked(keychain: KeychainRef(path: environment.keychainPath))
        }
    }

    private func openKeychain() throws(KeychainError) -> SecKeychain {
        try LegacyKeychainAPI.open(path: environment.keychainPath)
    }

    // 주입된 keychain으로 스코프한 ref-only locate. 시크릿을 복호화하지 않아 잠긴 상태에서도 성공한다.
    private func locate(_ slot: KeychainSlot, in keychain: SecKeychain) throws(KeychainError) -> CFTypeRef? {
        try AttributeQuery.copyMatching(service: slot.service, account: slot.account,
                                        searchList: [keychain], returning: .reference, op: .locate)
    }

    // MARK: - read-back verify

    private func readBackVerify(_ blob: Data, slot: KeychainSlot) async throws(KeychainError) {
        let stored: Data
        do {
            stored = try await read(slot)
        } catch {
            // read-back이 차단되면 op을 실은 케이스만 op=.write로 재태깅하고 op-없는 케이스는 그대로 전파한다.
            throw Self.retagReadBackError(error)
        }
        guard stored == blob else {
            throw .writeVerifyMismatch(slot: slot)
        }
    }

    private static func retagReadBackError(_ error: KeychainError) -> KeychainError {
        switch error {
        case .timedOut(_, let budget):
            return .timedOut(op: .write, budget: budget)
        case .securityCommandFailed(_, let exitCode, let stderr):
            return .securityCommandFailed(op: .write, exitCode: exitCode, stderr: stderr)
        case .nativeFailure(_, let status):
            return .nativeFailure(op: .write, status: status)
        case .keychainLocked, .entryMissing, .writeVerifyMismatch, .serviceNameRejected:
            return error
        }
    }

    // MARK: - write 라우팅 (라인 길이·문자셋 전제)

    internal enum WriteRoute: Equatable {
        case stdin(line: String)
        case argv([String])
    }

    // 라인이 4032 이하이고 account·keychainPath가 stdin-safe면 stdin, 그 외엔 argv 폴백.
    // 비대칭이 방향을 자명하게 한다 — false-argv는 성능만 손해로 무해하고 false-stdin은 손상이므로 의심되면 argv.
    static func routeWrite(blob: Data, account: String, service: String, keychainPath: String) -> WriteRoute {
        let hex = hexEncode(blob)
        let line = "add-generic-password -U -a \"\(account)\" -s \"\(service)\" -X \"\(hex)\" \"\(keychainPath)\"\n"
        // service는 이름 가드로 이미 stdin-safe이므로 account·keychainPath만 검사한다.
        let tokensStdinSafe = isStdinSafe(account) && isStdinSafe(keychainPath)
        if line.utf8.count <= maxStdinLine && tokensStdinSafe {
            return .stdin(line: line)
        }
        return .argv(["add-generic-password", "-U", "-a", account, "-s", service, "-X", hex, keychainPath])
    }

    // MARK: - 디코드 / 인코드 / 가드

    // 후행 개행 제거 후, 비어있지 않고 짝수 길이이며 전부 hex면 디코드, 아니면 raw.
    // 페이로드는 항상 '{'(0x7B, hex 숫자 아님)로 시작하므로 raw가 hex로 오인될 수 없어 판별이 total이다.
    static func decodeHexOrRaw(_ raw: Data) throws(KeychainError) -> Data {
        var bytes = [UInt8](raw)
        if bytes.last == 0x0A { bytes.removeLast() }
        guard !bytes.isEmpty else {
            // exit 0인데 빈 출력은 이상 — 빈 Data를 유효인 양 반환하지 않는다.
            throw .securityCommandFailed(op: .read, exitCode: 0, stderr: "exit 0 with empty output")
        }
        if bytes.count % 2 == 0 && bytes.allSatisfy(Self.isHexDigit) {
            var out = [UInt8]()
            out.reserveCapacity(bytes.count / 2)
            var i = 0
            while i < bytes.count {
                out.append((Self.hexValue(bytes[i]) << 4) | Self.hexValue(bytes[i + 1]))
                i += 2
            }
            return Data(out)
        }
        return Data(bytes)
    }

    static func hexEncode(_ data: Data) -> String {
        let digits = Array("0123456789abcdef".utf8)
        var out = [UInt8]()
        out.reserveCapacity(data.count * 2)
        for byte in data {
            out.append(digits[Int(byte >> 4)])
            out.append(digits[Int(byte & 0x0F)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    // ^[A-Za-z0-9 -]+$ — 비어있지 않고 영숫자·공백·하이픈만.
    static func isValidService(_ service: String) -> Bool {
        !service.isEmpty && service.utf8.allSatisfy { byte in
            (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
                || (byte >= 0x30 && byte <= 0x39) || byte == 0x20 || byte == 0x2D
        }
    }

    // non-stdin-safe ≡ "·\·개행·기타 제어문자(<0x20 또는 =0x7F). security -i의 큰따옴표 토크나이즈를 깨뜨릴 수 있다.
    static func isStdinSafe(_ token: String) -> Bool {
        token.utf8.allSatisfy { byte in
            if byte == 0x22 || byte == 0x5C { return false }   // " 또는 \
            if byte < 0x20 || byte == 0x7F { return false }    // 개행 포함 제어문자
            return true
        }
    }

    private static func isHexDigit(_ byte: UInt8) -> Bool {
        (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x46) || (byte >= 0x61 && byte <= 0x66)
    }

    private static func hexValue(_ byte: UInt8) -> UInt8 {
        switch byte {
        case 0x30...0x39: return byte - 0x30
        case 0x41...0x46: return byte - 0x41 + 10
        case 0x61...0x66: return byte - 0x61 + 10
        default: return 0
        }
    }
}
