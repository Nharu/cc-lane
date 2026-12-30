import Foundation
import Security
import os

// 프로덕션 어댑터의 오케스트레이션. security는 read fetch 와 store(write·createItem 공유) 에서만 spawn하며
// (시크릿 바이트 이동 전용), 나머지 질문(존재?·잠김?·어느 keychain?)은 in-process로 프롬프트 없이 답한다.
// 가변 상태가 없는 Sendable struct다.
internal struct SecurityCLIKeychain: KeychainStore, KeychainItemCreating {
    private let environment: KeychainEnvironment
    private let runner: SecuritySpawner

    /// 읽기 한 번의 제한 시간. 쓰기 뒤의 되읽기도 이 값을 쓴다.
    let readDeadline: Duration

    internal init(environment: KeychainEnvironment, runner: SecuritySpawner,
                  readDeadline: Duration = .seconds(2)) {
        self.environment = environment
        self.runner = runner
        self.readDeadline = readDeadline
    }

    private static let log = Logger(subsystem: "cc-lane.keychain", category: "adapter")

    private static let writeDeadline: Duration = .seconds(2)
    // stdin 라인이 4096에서 절단되어 성공 저장되는 최악 모드를 피하는 여유.
    // 이 상수는 두 불변식을 함께 진다 — 라우팅 경계(이 값을 넘으면 argv로 폴백)이자,
    // 테스트 더블의 절단 시뮬레이션이 재현하는 경계다. 바꾸면 두 쪽을 함께 봐야 한다.
    static let maxStdinLine = 4032
    // security가 항목을 찾지 못했을 때의 종료 코드. preflight가 없는 슬롯을 이미 선점하므로
    // 이 코드는 preflight 이후 항목이 사라진 경우에만 도달한다.
    private static let itemNotFoundExit: Int32 = 44
    // `-U` 없는 add-generic-password 가 이미 있는 항목을 만났을 때의 종료 코드. 테스트 더블이 같은 값을
    // 실어 두 구현이 하나의 관측 계약을 제시한다.
    static let itemDuplicateExit: Int32 = 45

    // MARK: - KeychainStore

    func read(_ slot: KeychainSlot) async throws(KeychainError) -> Data {
        try preflight(slot)
        let arguments = ["find-generic-password", "-a", slot.account, "-w", "-s", slot.service, environment.keychainPath]
        let result = try await runner.run(.read, arguments: arguments, stdin: nil, deadline: readDeadline)
        switch result.exitCode {
        case 0:
            return try Self.decodeHexOrRaw(result.stdout)
        case Self.itemNotFoundExit:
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
        // 2. 왕복 가드(무 I/O) — 저장해도 원본을 되찾을 수 없는 blob은 여기서 끊는다.
        //    커밋 지점보다 앞이라 store를 손대지 않는다. 통과시키면 기존 값을 덮어써 파괴한 뒤
        //    사후조건 검증에서 실패하고, 그 실패값의 멱등 재커밋은 고정점이 없어 종료하지 않는다.
        guard Self.roundTrips(blob) else {
            throw .blobRejected(slot: slot)
        }
        // 3. pre-flight — 존재 + 잠금, spawn 없음.
        try preflight(slot)
        // 4~6. 라우팅·spawn·exit 처리·read-back verify.
        try await store(blob, at: slot, update: true)
    }

    // 정확한 바이트 라인 구성 후 전제로 라우팅(read-back 아님) → spawn → exit 처리 → read-back verify.
    // write 와 createItem 이 공유하며, 둘의 차이는 `-U` 유무뿐이다.
    private func store(_ blob: Data, at slot: KeychainSlot, update: Bool) async throws(KeychainError) {
        let result: SpawnResult
        switch Self.routeWrite(blob: blob, account: slot.account, service: slot.service,
                               keychainPath: environment.keychainPath, update: update) {
        case .stdin(let line):
            // stdin 경로 — 정확한 바이트를 자식 stdin에.
            result = try await runner.run(.write, arguments: ["-i"], stdin: Data(line.utf8), deadline: Self.writeDeadline)
        case .argv(let arguments):
            // argv 폴백(필수) — 따옴표·-i 없음, 라인버퍼 절단 없음. 의심되면 이쪽으로 편향.
            // 노출을 운영 관점에서 보이게 남긴다(경로 선택은 바꾸지 않는다 — 대안이 없다).
            Self.log.warning("credential write via argv (hex visible to same-uid ps); intrinsic security-CLI limitation")
            result = try await runner.run(.write, arguments: arguments, stdin: nil, deadline: Self.writeDeadline)
        }
        // exit 처리 — 생성에서 항목이 이미 있으면 security 의 중복 종료 코드가 그대로 실린다.
        guard result.exitCode == 0 else {
            throw .securityCommandFailed(op: .write, exitCode: result.exitCode,
                                         stderr: String(decoding: result.stderr, as: UTF8.self))
        }
        // read-back verify — exit 0으로 store는 이미 커밋됐으나 exit 0만으로 성공을 주장하지 않는다.
        try await readBackVerify(blob, slot: slot)
    }

    // MARK: - KeychainItemCreating

    func createItem(_ blob: Data, at slot: KeychainSlot) async throws(KeychainError) {
        // 1. 이름 가드(무 I/O).
        guard Self.isValidService(slot.service) else {
            throw .serviceNameRejected(service: slot.service)
        }
        // 2. vault 값역 가드(무 I/O) — 라이브 레인 슬롯은 spawn 이전에 끊는다.
        guard VaultSlotNaming.isVaultManaged(service: slot.service) else {
            throw .serviceNameRejected(service: slot.service)
        }
        // 3. 왕복 가드(무 I/O).
        guard Self.roundTrips(blob) else {
            throw .blobRejected(slot: slot)
        }
        // 4. keychain 잠금 점검, spawn 없음.
        try requireUnlockedKeychain()
        // 5~7. `-U` 없이 저장 — 있는 항목이면 security 가 중복으로 실패한다 — 그리고 read-back verify.
        try await store(blob, at: slot, update: false)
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
        // holder를 조회해 ref가 살아있는 항목임을 확인한다. 경로를 비교·대조하지는 않는다 —
        // locate가 주입된 keychain으로 스코프되어 있어 반환 ref는 정의상 그 경로의 항목이고,
        // 경로 문자열의 단일 출처도 주입값이다.
        _ = try LegacyKeychainAPI.containingKeychain(ofItemRef: ref)
        return KeychainRef(path: environment.keychainPath)
    }

    // MARK: - 단일 네이티브 lock 점검 (생성 전용)

    // 생성은 아직 없는 항목이 대상이라 항목 기준 holder 를 찾을 수 없다 — 주입된 keychain 자체의 잠금을 본다.
    private func requireUnlockedKeychain() throws(KeychainError) {
        let keychain = try openKeychain()
        if try !LegacyKeychainAPI.isUnlocked(keychain) {
            throw .keychainLocked(keychain: KeychainRef(path: environment.keychainPath))
        }
    }

    // MARK: - 단일 네이티브 pre-flight — spawn 0으로 라이브-슬롯 생성과 잠긴-keychain spawn을 자식 이전에 닫는다

    // ref-only locate(못 찾으면 entryMissing) → holder 발견 → 잠금 사전점검(잠김이면 keychainLocked).
    // 잠긴 keychain 대상 spawn과 없는 항목의 라이브 생성을 자식 이전에 모두 막는다.
    //
    // "없는 항목을 생성하지 않는다"는 불변식의 범위는 이 preflight 시점이다. preflight 통과 후
    // write spawn 전에 다른 프로세스가 슬롯을 지우면 -U가 그 슬롯을 되살릴 수 있으나, 변형이
    // 단일 라이터 레인에서만 일어나므로 남는 위험은 낮다.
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

    // read-back 실패를 write 쪽 에러로 옮기는 규칙. 테스트 더블도 같은 규칙을 써야 두 구현이
    // 하나의 관측 계약을 제시한다.
    static func retagReadBackError(_ error: KeychainError) -> KeychainError {
        switch error {
        case .timedOut(_, let budget):
            return .timedOut(op: .write, budget: budget)
        case .securityCommandFailed(_, let exitCode, let stderr):
            return .securityCommandFailed(op: .write, exitCode: exitCode, stderr: stderr)
        case .nativeFailure(_, let status):
            return .nativeFailure(op: .write, status: status)
        case .emptyReadResult:
            return .emptyReadResult(op: .write)
        // blobRejected는 커밋 지점 이전 순수 입력 가드에서만 나오므로 read-back 경로에서는 생성되지
        // 않는다 — 재태깅 대상이 아니라 그대로 통과시키는 것이 유일하게 옳다.
        case .keychainLocked, .entryMissing, .writeVerifyMismatch, .serviceNameRejected, .blobRejected:
            return error
        }
    }

    // MARK: - write 라우팅 (라인 길이·문자셋 전제)

    internal enum WriteRoute: Equatable {
        case stdin(line: String)
        case argv([String])
    }

    /// `security -i`에 보낼 write 한 줄을 구성한다. 라우팅 판정과 테스트 더블의 절단 시뮬레이션이
    /// 같은 문자열을 봐야 하므로 유일한 구성 지점으로 둔다 — 한쪽만 바뀌면 절단 오라클이 조용히 무효가 된다.
    /// `update` 가 거짓이면 `-U` 를 싣지 않는다 — 항목 생성(`createItem`)의 라인이며, 있는 항목에서는
    /// `security` 가 덮어쓰지 않고 중복으로 실패한다.
    static func writeLine(account: String, service: String, hex: String, keychainPath: String,
                          update: Bool = true) -> String {
        let flag = update ? " -U" : ""
        return "add-generic-password\(flag) -a \"\(account)\" -s \"\(service)\" -X \"\(hex)\" \"\(keychainPath)\"\n"
    }

    // 라인이 4032 이하이고 모든 토큰이 stdin-safe면 stdin, 그 외엔 argv 폴백.
    // 비대칭이 방향을 자명하게 한다 — false-argv는 성능만 손해로 무해하고 false-stdin은 손상이므로 의심되면 argv.
    static func routeWrite(blob: Data, account: String, service: String, keychainPath: String,
                           update: Bool = true) -> WriteRoute {
        let hex = hexEncode(blob)
        let line = writeLine(account: account, service: service, hex: hex, keychainPath: keychainPath,
                             update: update)
        // service도 직접 검사한다 — write()의 이름 가드가 이미 걸러내지만, 이 함수는 가드를 거치지 않고
        // 직접 호출될 수 있으므로 호출자 가드에만 의존하지 않는다(방어 심층).
        let tokensStdinSafe = isStdinSafe(account) && isStdinSafe(service) && isStdinSafe(keychainPath)
        // 길이는 문자 수가 아니라 UTF-8 바이트 수로 잰다 — 절단은 자식이 읽는 바이트 스트림에서
        // 일어나므로, 비-ASCII가 섞이면 문자 수 기준은 실제 바이트를 과소평가해 절단을 놓친다.
        if line.utf8.count <= maxStdinLine && tokensStdinSafe {
            return .stdin(line: line)
        }
        // argv 폴백은 hex 자격증명을 자식 argv에 실어 같은-uid 프로세스의 ps에 노출한다.
        // security에 파일·fd 입력이 없어 이 크기의 시크릿을 argv 밖으로 보낼 방법이 없으며,
        // 배포된 claude 바이너리(2.1.220, 2026-07-28 판독)도 같은 4032 임계에서 같은 argv 폴백을
        // 수행한다 — 폴백 배열에 hex를 그대로 싣는 것까지 동일하다. 새 노출이 아니라 기존 한계다.
        // 다만 우리의 argv 노출 집합은 참조 구현의 **상위집합**이며, 독립적인 근거가 둘이다.
        // (1) 척도 — 임계 숫자 4032는 같지만 우리는 위 line.utf8.count로 UTF-8 바이트를 재고
        //     참조 구현은 JS String.length, 즉 UTF-16 단위로 잰다. 같은 문자열의 바이트 수는 항상
        //     단위 수 이상이므로 비-ASCII가 섞이면 우리가 먼저 임계를 넘는다.
        // (2) 라인 길이 — 참조 구현의 write 라인에는 keychain 경로 토큰이 아예 없다(기본 keychain에
        //     의존하며 폴백 argv 배열에도 경로가 없다). 우리는 명시 경로를 하나 더 실으므로 같은
        //     페이로드에서 항상 그만큼 길다. 이쪽은 ASCII 경로에서도 무조건 성립한다.
        // 비-ASCII가 들어올 수 있는 토큰은 account 와 keychainPath 다. service 만 이름 가드가
        // ASCII로 잠그고(isValidService), 나머지 둘은 isStdinSafe 만 거치는데 그건 큰따옴표·
        // 역슬래시·제어문자만 막고 0x80 이상은 통과시킨다. account 는 참조 구현 라인에도 있으므로
        // 척도 차는 양쪽에서 관측될 수 있고, 우리 쪽에만 있는 것은 경로 토큰이다
        // (예: 홈 디렉터리에 한글이 든 경우).
        // 그래도 척도를 맞추지 않는다 — 절단은 자식이 읽는 바이트 스트림에서 일어나므로 바이트로
        // 재는 쪽이 옳고, UTF-16 단위로 재면 비-ASCII 라인의 실제 바이트 수를 과소평가해 절단을 놓친다.
        // (유일한 대안인 -i 라인은 4096자에서 절단되어 조용히 손상 저장 — 더 나쁘다.)
        return .argv(["add-generic-password"] + (update ? ["-U"] : [])
                     + ["-a", account, "-s", service, "-X", hex, keychainPath])
    }

    // MARK: - 와이어 모델

    /// 저장된 시크릿이 `find -w`로 돌아올 때의 형태.
    internal enum WireForm { case raw, hex }

    /// 전부 출력 가능 ASCII(0x20–0x7E)면 raw, 아니면 hex — 실 `security` 왕복에서 관측한 규칙.
    /// 빈 값은 raw가 아니다(출력 가능 바이트가 하나도 없으므로).
    static func wireForm(for data: Data) -> WireForm {
        let allPrintable = !data.isEmpty && data.allSatisfy { $0 >= 0x20 && $0 <= 0x7E }
        return allPrintable ? .raw : .hex
    }

    /// blob이 저장 후 `find -w`로 돌아올 바이트.
    static func wire(for data: Data) -> [UInt8] {
        switch wireForm(for: data) {
        case .raw: return [UInt8](data)
        case .hex: return Array(hexEncode(data).utf8)
        }
    }

    /// 와이어를 거쳐 원본이 그대로 복원되는지 — write의 사후조건이 달성 가능한지의 판정.
    /// 술어를 손으로 전개하지 않고 프로덕션 디코더를 그대로 합성해, 디코더가 바뀌면 판정도 함께
    /// 바뀌도록 만든다(거부 집합은 빈 값과 짝수 길이 전부-hex 값이다).
    static func roundTrips(_ blob: Data) -> Bool {
        (try? decodeHexOrRaw(Data(wire(for: blob)))) == blob
    }

    // MARK: - 디코드 / 인코드 / 가드

    // 후행 개행 제거 후, 비어있지 않고 짝수 길이이며 전부 hex면 디코드, 아니면 raw.
    // 페이로드는 항상 '{'(0x7B, hex 숫자 아님)로 시작하므로 raw가 hex로 오인될 수 없어 판별이 total이다.
    static func decodeHexOrRaw(_ raw: Data) throws(KeychainError) -> Data {
        var bytes = [UInt8](raw)
        if bytes.last == 0x0A { bytes.removeLast() }
        guard !bytes.isEmpty else {
            // 정상 종료했는데 출력이 비었다 — 빈 Data를 유효인 양 반환하지 않는다.
            // 전용 케이스라 securityCommandFailed.exitCode는 항상 비영으로 유지된다.
            throw .emptyReadResult(op: .read)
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
