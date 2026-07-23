import Foundation

// Keychain 어댑터의 동결 표면 — 하류 소비자가 여기에만 코딩한다.
// 리뷰 통과 시 이 파일의 프로토콜·값 타입·에러 택소노미가 동결되며,
// 어댑터 구현(SecurityCLIKeychain·InMemoryKeychain)은 이 계약을 충족한다.

/// CC 슬롯을 식별하는 값. 호출자는 항상 슬롯으로 사고하고 argv 조립이나
/// 어느 keychain이 담는지는 신경 쓰지 않는다. Equatable/Hashable이라 더블·픽스처가 키로 삼는다.
internal struct KeychainSlot: Sendable, Equatable, Hashable {
    internal let service: String   // CC 슬롯명 (예: "Claude Code-credentials-<suffix>")
    internal let account: String   // 레인 계정 (-a 인자)
    internal init(service: String, account: String) {
        self.service = service
        self.account = account
    }
}

/// ref-only locate가 이름 짓는 keychain 파일. 기본 keychain 복사(SecKeychainCopyDefault)가 아니라
/// 슬롯을 실제로 담은 holder에서 도출한 경로를 담는다.
internal struct KeychainRef: Sendable, Equatable {
    internal let path: String
    internal init(path: String) {
        self.path = path
    }
}

internal enum KeychainLockStatus: Sendable, Equatable { case unlocked, locked }

/// 실패 케이스에 어떤 연산 중이었는지를 실어 에러 라우팅을 정밀하게 한다.
internal enum KeychainOp: Sendable, Equatable { case read, write, entryExists, probeLock, locate }

internal protocol KeychainStore: Sendable {
    /// 시크릿 블롭을 가져온다. 복호화하는 유일한 read이자 `security`를 spawn하는 유일한 read.
    /// hex-or-raw 판별이 total이다. 저장된 바이트를 그대로 반환하며 JSON 파싱은 하지 않는다
    /// (파싱은 상위 정규화 계층의 몫).
    func read(_ slot: KeychainSlot) async throws(KeychainError) -> Data

    /// 기존 슬롯을 덮어쓴다. 없는 항목을 절대 생성하지 않는다(-U-on-missing 위험).
    /// 사후조건: 정상 반환 시 read(slot)이 blob과 바이트 동일 — 내부 read-back으로 보장한다.
    /// 디코드 바이트가 불일치하면 .writeVerifyMismatch를 throw(진짜 손상). read-back 자체가 차단되면
    /// op을 실은 케이스(timedOut/securityCommandFailed/nativeFailure)만 op=.write로 재태깅하고,
    /// op이 없는 케이스(keychainLocked/entryMissing)는 그대로 throw한다. 단 write spawn이 exit 0을
    /// 받은 순간 store는 이미 커밋(securityd 원자성)이므로 '커밋됨 + 미검증'으로 다룬다 —
    /// exit 0만으로 성공을 보고하지 않는다.
    func write(_ blob: Data, to slot: KeychainSlot) async throws(KeychainError)

    /// 존재 여부. in-process(속성만 조회, 시크릿 미반환)로 답하며 spawn하지 않는다.
    func entryExists(_ slot: KeychainSlot) async throws(KeychainError) -> Bool

    /// slot을 담은 keychain의 프롬프트 없는 잠금 사전점검. spawn하지 않는다.
    func probeLockStatus(_ slot: KeychainSlot) async throws(KeychainError) -> KeychainLockStatus

    /// slot을 실제로 담은 keychain을 ref-only locate로 이름 짓는다.
    /// spawn하지 않으며 잠긴 상태에서도 동작한다.
    func containingKeychain(_ slot: KeychainSlot) async throws(KeychainError) -> KeychainRef
}

/// 모든 실패가 상류 에러 택소노미로 라우팅 가능함을 타입 레벨에서 강제한다.
/// 원 Foundation/Security 에러는 어댑터 경계를 넘지 못한다.
internal enum KeychainError: Error, Sendable, Equatable {
    case entryMissing(slot: KeychainSlot)                                        // 슬롯 부재 — 로그인 안내로 라우팅
    case keychainLocked(keychain: KeychainRef)                                   // 잠긴 keychain — 게이트 닫고 상태 폴링
    case timedOut(op: KeychainOp, budget: Duration)                              // 예산 초과 — degraded/unknown-state
    case writeVerifyMismatch(slot: KeychainSlot)                                 // read-back 바이트 불일치 — 손상/절단
    case serviceNameRejected(service: String)                                   // 이름 가드 실패 — hard config abort
    case securityCommandFailed(op: KeychainOp, exitCode: Int32, stderr: String) // fail-closed catch-all
    case nativeFailure(op: KeychainOp, status: OSStatus)                         // 네이티브 조회 OSStatus != 0
}

/// spawn된 자식 프로세스의 종료 결과.
internal struct SpawnResult: Sendable {
    internal let exitCode: Int32
    internal let stdout: Data
    internal let stderr: Data
    internal init(exitCode: Int32, stdout: Data, stderr: Data) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

internal protocol SecuritySpawner: Sendable {
    /// stdin == nil → 순수 argv 경로. stdin != nil → `security -i` 경로(정확한 바이트를 자식 stdin에).
    /// 경로 선택은 호출자가 사전 계산한 라인 길이·문자셋으로 하며 spawner는 read-back으로 라우팅하지 않는다.
    /// deadline을 강제하고, 만료 시 SIGTERM → grace → SIGKILL로 회수한 뒤 .timedOut을 throw한다.
    /// 실행 실패(자식 미기동)는 .securityCommandFailed(exitCode: -1)로 throw한다.
    /// 실행 후 종료한 자식(코드 44 포함)은 SpawnResult로 반환한다.
    /// 블로킹 spawn을 호출자 executor 밖 전용 컨텍스트에서 실행하고, stdout·stderr를 동시에 읽어
    /// 파이프 버퍼 교착을 막는다.
    func run(_ op: KeychainOp, arguments: [String], stdin: Data?, deadline: Duration)
        async throws(KeychainError) -> SpawnResult
}
