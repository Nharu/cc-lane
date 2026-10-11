import Foundation

// Keychain 어댑터의 동결 표면 — 하류 소비자가 여기에만 코딩한다.
// 리뷰 통과 시 이 파일의 프로토콜·값 타입·에러 택소노미가 동결되며,
// 어댑터 구현(SecurityCLIKeychain·InMemoryKeychain)은 이 계약을 충족한다.
//
// **타입 다섯과 잠금 탐침 프로토콜만 `package` 이고 멤버는 넓히지 않는다.** 첫 소비자인 앱은
// 틱마다 잠금 상태를 묻는 한 가지 일만 하며, 그 호출이 서명으로 끌고 오는 타입이 이 다섯이다 —
// 탐침의 서명에 슬롯·잠금 상태·에러가, 에러의 케이스에 keychain 참조와 스텝이 실린다.
// 요구사항은 프로토콜의 접근 수준을 따르므로, 자격증명을 움직이는 `read`·`write` 와 `entryExists`·
// `containingKeychain` 은 `package` 인 `KeychainLockProbe` 가 아니라 internal 인 `KeychainStore` 에
// 둔다. 앱이 받는 값은 탐침 타입이라 그 넷은 앱에서 컴파일되지 않는다. 이니셜라이저와 저장
// 프로퍼티는 internal 로 남는다 — 슬롯은 `KeychainStores` 가 이름 대수에서 만들어 건네고,
// 앱이 서비스명 문자열을 직접 조립할 자리를 두지 않는다.

/// CC 슬롯을 식별하는 값. 호출자는 항상 슬롯으로 사고하고 argv 조립이나
/// 어느 keychain이 담는지는 신경 쓰지 않는다. Equatable/Hashable이라 더블·픽스처가 키로 삼는다.
package struct KeychainSlot: Sendable, Equatable, Hashable {
    internal let service: String   // CC 슬롯명 (예: "Claude Code-credentials-<suffix>")
    internal let account: String   // 레인 계정 (-a 인자)
    internal init(service: String, account: String) {
        self.service = service
        self.account = account
    }
}

/// ref-only locate가 이름 짓는 keychain 파일. 기본 keychain 복사(SecKeychainCopyDefault)가 아니라
/// 슬롯을 실제로 담은 holder에서 도출한 경로를 담는다.
package struct KeychainRef: Sendable, Equatable {
    internal let path: String
    internal init(path: String) {
        self.path = path
    }
}

package enum KeychainLockStatus: Sendable, Equatable { case unlocked, locked }

/// 실패한 **내부 스텝**을 가리킨다 — 호출된 API 메서드가 아니다.
/// `read`/`write`는 `security`를 spawn하는 연산이고, `locate`/`probeLock`은 그 앞단 네이티브 스텝이다.
///
/// op을 싣는 에러는 4종(`timedOut`·`securityCommandFailed`·`emptyReadResult`·`nativeFailure`)이라
/// 표면상 16조합이지만 **실제 생성되는 조합은 9개뿐이고 나머지 7개는 생성되지 않는다**.
/// 그 7개로 분기하는 하류 라우팅은 영원히 매칭되지 않으며, 죽은 분기를 컴파일러가 경고해주지
/// 않으므로 이 목록이 유일한 방어선이다.
/// - spawn 계열(`timedOut`·`securityCommandFailed`·`emptyReadResult`)은 `.read`/`.write`만 싣는다.
///   spawn을 여는 지점이 read fetch와 write store 둘뿐이고 read-back 재태깅도 `.write`로만 쓰기
///   때문이다 → `.probeLock`/`.locate` 조합 6개는 생성되지 않는다.
/// - `nativeFailure`는 `.locate`/`.probeLock`/`.write`만 싣는다. 네이티브 스텝은 pre-flight에만
///   있어 어떤 API 메서드든 여기서 실패하면 `.locate`/`.probeLock`으로 도착하고, `.write`는
///   read-back 재태깅이 다시 쓴다 → **`nativeFailure(op: .read)`는 생성되지 않는다**.
package enum KeychainOp: Sendable, Equatable { case read, write, probeLock, locate }

/// keychain 의 잠금 상태만 묻는 표면. 실행 타깃이 keychain 에서 부를 수 있는 것은 이것뿐이다.
package protocol KeychainLockProbe: Sendable {
    /// slot을 담은 keychain의 프롬프트 없는 잠금 사전점검. spawn하지 않는다.
    func probeLockStatus(_ slot: KeychainSlot) async throws(KeychainError) -> KeychainLockStatus
}

internal protocol KeychainStore: KeychainLockProbe {
    /// 시크릿 블롭을 가져온다. 복호화하는 유일한 read이자 `security`를 spawn하는 유일한 read.
    /// 저장된 바이트를 그대로 반환하며 JSON 파싱은 하지 않는다(파싱은 상위 정규화 계층의 몫).
    ///
    /// hex-or-raw 판별의 total성은 페이로드가 항상 `{`(비-hex 바이트)로 시작하는 CC-JSON이라는
    /// 전제에 의존한다. 이 전제 밖에서 외부 시드된 값 — 짝수 길이이고 전부 hex 숫자인 출력 가능
    /// 문자열 — 은 raw로 저장됐더라도 hex로 오디코드될 수 있다.
    /// 단 이 어댑터의 `write`를 통해 저장된 값은 왕복 가드가 걸러내므로, 이 hazard는 외부에서
    /// 시드된 경로에 한정된다.
    ///
    /// 서비스명 이름 가드(`^[A-Za-z0-9 -]+$`)는 **`write` 전용**이다 — 이 `read`와
    /// `entryExists`·`probeLockStatus`·`containingKeychain`은 가드 없이 동작한다. 그래서 가드를
    /// 통과하지 못하는 서비스명(예: suffix에 `_`나 `.`이 든 슬롯)은 **읽을 수는 있으나 쓸 수는 없는
    /// 슬롯**으로 계약상 존재하며, 그런 슬롯의 `write`는 어떤 I/O보다 먼저 `.serviceNameRejected`로
    /// 끝난다. 비대칭은 의도된 것이다 — 가드가 막는 것은 `security -i` 라인의 토크나이즈 손상이고,
    /// read 계열은 그 라인을 만들지 않는다.
    func read(_ slot: KeychainSlot) async throws(KeychainError) -> Data

    /// 기존 슬롯을 덮어쓴다. pre-flight 시점에 없는 항목은 생성하지 않는다(-U-on-missing 위험).
    /// 다만 이 보장의 범위는 pre-flight 시점이다 — pre-flight 통과 후 store 커밋 전에 다른 프로세스가
    /// 슬롯을 지우면 `-U`가 그 슬롯을 되살릴 수 있다(단일 라이터 레인이라 남는 위험은 낮다).
    ///
    /// 사전조건: blob은 와이어 왕복이 가능해야 한다 — 빈 값과 짝수 길이 전부-hex 값은 거부되어
    /// `.blobRejected`로 도착한다(어떤 I/O보다 먼저 판정되므로 store는 손대지 않는다).
    ///
    /// 사후조건: 정상 반환 시 read(slot)이 blob과 바이트 동일 — 내부 read-back으로 보장한다.
    /// 디코드 바이트가 불일치하면 .writeVerifyMismatch를 throw(진짜 손상). read-back 자체가 차단되면
    /// op을 실은 케이스(timedOut/securityCommandFailed/nativeFailure/emptyReadResult)만 op=.write로
    /// 재태깅하고, op이 없는 케이스(keychainLocked/entryMissing)는 그대로 throw한다.
    ///
    /// 실패값의 커밋 의미는 **store 커밋 지점 기준**으로 세 갈래다(커밋 지점 = 자식이 securityd에
    /// 변형을 넘기는 순간이고, write spawn의 exit 0은 그 커밋의 **관측 신호**이지 커밋 시점 자체가
    /// 아니다; securityd 원자성으로 커밋 전후에 부분 저장이 없다):
    /// - **스토어 확정 미변경**(커밋 지점 이전 전용): `serviceNameRejected`, `blobRejected`,
    ///   `nativeFailure(op: .locate/.probeLock)`.
    /// - **구분 불가**(양쪽이 같은 값으로 도착): `keychainLocked`, `entryMissing`,
    ///   `timedOut(op: .write)`, `securityCommandFailed(op: .write)`.
    /// - **스토어 확정 커밋됨·미검증**(커밋 지점 이후 전용): `nativeFailure(op: .write)`,
    ///   `emptyReadResult(op: .write)`, `writeVerifyMismatch`.
    ///
    /// `op`으로 커밋 여부를 일반화하지 말 것 — 양쪽을 가르는 케이스는 `nativeFailure` 하나뿐이다
    /// (pre-flight는 `.locate`/`.probeLock`만 만들고 read-back 재태깅이 `.write`로 다시 쓴다).
    /// `timedOut`·`securityCommandFailed`는 커밋 지점 이전 실패도 이미 `.write`를 달고 온다.
    ///
    /// 구분 불가 갈래의 복구는 멱등 재커밋+재검증(게이트 통과 대기 → 재커밋 → 재검증)이며,
    /// 그 절차가 둘을 구분할 필요가 없다. exit 0만으로 성공을 보고하지 않는다.
    func write(_ blob: Data, to slot: KeychainSlot) async throws(KeychainError)

    /// 존재 여부. in-process(속성만 조회, 시크릿 미반환)로 답하며 spawn하지 않는다.
    func entryExists(_ slot: KeychainSlot) async throws(KeychainError) -> Bool

    /// slot을 실제로 담은 keychain을 ref-only locate로 이름 짓는다.
    /// spawn하지 않으며 잠긴 상태에서도 동작한다.
    func containingKeychain(_ slot: KeychainSlot) async throws(KeychainError) -> KeychainRef
}

/// 없는 vault 항목을 새로 만드는 능력. `KeychainStore.write` 가 없는 슬롯을 만들지 않는 것과 짝을 이루며,
/// 만들기만 하고 덮어쓰지 않는다 — 그래서 쓰기 경로를 느슨하게 하지 않고 따로 둔다.
///
/// 사전조건: 서비스명이 이름 가드를 통과하고 vault 슬롯 대수의 값역(``VaultSlotNaming/isVaultManaged(service:)``)
/// 안에 있어야 한다. 값역 밖 — 라이브 레인 슬롯 포함 — 은 어떤 I/O 보다 먼저 `.serviceNameRejected` 로 끝나므로
/// 이 능력으로 라이브 슬롯을 만들 수 없다. blob 은 `write` 와 같은 왕복 가드를 지난다.
///
/// 항목이 이미 있으면 덮어쓰지 않고 `security` 의 중복 종료 코드를 실은 `.securityCommandFailed(op: .write, …)`
/// 로 끝난다. 정상 반환 시 `read(slot)` 이 blob 과 바이트 동일하다 — `write` 와 같은 read-back 으로 보장한다.
internal protocol KeychainItemCreating: Sendable {
    func createItem(_ blob: Data, at slot: KeychainSlot) async throws(KeychainError)
}

/// 모든 실패가 상류 에러 택소노미로 라우팅 가능함을 타입 레벨에서 강제한다.
/// 원 Foundation/Security 에러는 어댑터 경계를 넘지 못한다.
///
/// 페이로드 배분 규칙: `op`은 **호출자가 알 수 없는 정보**(어느 내부 스텝에서 실패했는가)라 싣고,
/// `slot`/`service`/`keychain`은 **라우팅된 자원의 식별자**라 그 자원이 실패의 주체일 때 싣는다.
/// 실패의 주체가 **시크릿 바이트**일 때는 그 값 대신 `slot`을 라우팅 핸들로 싣는다
/// (`blobRejected`의 거부된 blob도, `writeVerifyMismatch`의 기대·실제 바이트도 자격증명 자체다).
/// 시크릿이 아닌 위반 값은 그대로 싣는다(`serviceNameRejected`의 `service`).
/// 그 밖의 연관값(`budget`·`exitCode`·`stderr`·`status`)은 라우팅 입력이 아니라 진단값이며,
/// 분기 조건이 아니라 로그·보고용이다.
package enum KeychainError: Error, Sendable, Equatable {
    case entryMissing(slot: KeychainSlot)                                        // 슬롯 부재 — 로그인 안내로 라우팅
    case keychainLocked(keychain: KeychainRef)                                   // 잠긴 keychain — 게이트 닫고 상태 폴링
    case timedOut(op: KeychainOp, budget: Duration)                              // 예산 초과 — degraded/unknown-state
    case writeVerifyMismatch(slot: KeychainSlot)                                 // read-back 바이트 불일치 — 손상/절단
    case serviceNameRejected(service: String)                                   // 이름 가드 실패 — hard config abort
    /// 저장 불가한 blob — 와이어 왕복 인코딩이 원본을 복원하지 못해 사후조건을 달성할 수 없다.
    /// **write 경로 전용**이며 read/read-back에서는 생성되지 않는다(가드가 커밋 지점 이전에만 있다).
    /// 거부 집합은 빈 값과 짝수 길이 전부-hex 값뿐이므로, 거부는 CC-JSON 전제(선두 `{`)를 벗어난
    /// blob에서만 일어난다 — 그 전제 안의 페이로드는 결코 거부되지 않는다(`read`의 hex-or-raw
    /// hazard와 같은 전제의 뒷면이다).
    /// 그래서 이 케이스는 정상 페이로드의 실패가 아니라 계약 밖 바이트가 들어왔다는 신호다.
    /// 복구는 blob을 교정해 재시도하는 것이며, 교정 수단이 없다면 — 거부된 바이트가 곧 저장하려던
    /// 값 자체라면 — 재시도는 고정점이 없다. 그 경우는 상류 계약 위반으로 다뤄야 하고 이 어댑터로는
    /// 저장할 수 없다.
    case blobRejected(slot: KeychainSlot)
    case emptyReadResult(op: KeychainOp)                                         // 정상 종료했으나 출력이 빔 — 빈 blob 금지
    case securityCommandFailed(op: KeychainOp, exitCode: Int32, stderr: String) // fail-closed catch-all, exitCode는 항상 비영
    case nativeFailure(op: KeychainOp, status: OSStatus)                         // 네이티브 조회 OSStatus != 0
}
