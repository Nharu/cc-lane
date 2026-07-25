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
internal enum KeychainOp: Sendable, Equatable { case read, write, probeLock, locate }

internal protocol KeychainStore: Sendable {
    /// 시크릿 블롭을 가져온다. 복호화하는 유일한 read이자 `security`를 spawn하는 유일한 read.
    /// 저장된 바이트를 그대로 반환하며 JSON 파싱은 하지 않는다(파싱은 상위 정규화 계층의 몫).
    ///
    /// hex-or-raw 판별의 total성은 페이로드가 항상 `{`(비-hex 바이트)로 시작하는 CC-JSON이라는
    /// 전제에 의존한다. 이 전제 밖에서 외부 시드된 값 — 짝수 길이이고 전부 hex 숫자인 출력 가능
    /// 문자열 — 은 raw로 저장됐더라도 hex로 오디코드될 수 있다.
    func read(_ slot: KeychainSlot) async throws(KeychainError) -> Data

    /// 기존 슬롯을 덮어쓴다. 없는 항목을 절대 생성하지 않는다(-U-on-missing 위험).
    /// 사후조건: 정상 반환 시 read(slot)이 blob과 바이트 동일 — 내부 read-back으로 보장한다.
    /// 디코드 바이트가 불일치하면 .writeVerifyMismatch를 throw(진짜 손상). read-back 자체가 차단되면
    /// op을 실은 케이스(timedOut/securityCommandFailed/nativeFailure/emptyReadResult)만 op=.write로
    /// 재태깅하고, op이 없는 케이스(keychainLocked/entryMissing)는 그대로 throw한다. 단 write spawn이
    /// exit 0을 받은 순간 store는 이미 커밋(securityd 원자성)이므로 '커밋됨 + 미검증'으로 다룬다 —
    /// exit 0만으로 성공을 보고하지 않는다.
    ///
    /// 택소노미 불변식: throw된 write-side `keychainLocked`/`timedOut`/`securityCommandFailed`/
    /// `nativeFailure`는 결코 '스토어 미변경'을 뜻하지 않는다(pre-flight 실패와 read-back 실패가
    /// 같은 값으로 도착한다). 두 경우 모두 멱등 재커밋+재검증(게이트 통과 대기 → 재커밋 → 재검증)으로
    /// 복구하며, 그 복구 절차가 둘을 구분할 필요가 없다.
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
    case emptyReadResult(op: KeychainOp)                                         // 정상 종료했으나 출력이 빔 — 빈 blob 금지
    case securityCommandFailed(op: KeychainOp, exitCode: Int32, stderr: String) // fail-closed catch-all, exitCode는 항상 비영
    case nativeFailure(op: KeychainOp, status: OSStatus)                         // 네이티브 조회 OSStatus != 0
}
