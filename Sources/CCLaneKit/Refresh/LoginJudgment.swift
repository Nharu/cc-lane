import Foundation

// 계정마다 「이 config_dir 로 띄운 CC 가 인증에 실패하리라는 양성 증거가 있는가」를 판정한 결과 타입.
//
// 실행 타깃이 싣는 것은 carry 의 선 위 토큰뿐이므로, 요청·주체·토큰과 판정의 주체·시각·carry 만
// `package` 로 열고 판정 근거는 모두 internal 로 둔다. 근거가 열리면 실행 타깃이 그것을 파일에 실을
// 길이 생긴다.
//
// 결과 타입이 드는 문자열은 넷뿐이다: 주체의 id·configDir, 슬롯 서비스명, 읽기 억제의 슬롯.
// 토큰과 그 어떤 다이제스트, 블롭, stderr, Error 값은 여기에 들어오지 않는다.

/// 판정할 계정 하나. `configDir` 는 인벤토리의 값을 축자로 든다 — URL 로 바꾸면 끝 슬래시가
/// 떨어져 다른 슬롯을 가리킨다.
package struct LoginSubject: Sendable, Equatable {
    package let id: String
    package let configDir: String

    package init(id: String, configDir: String) {
        self.id = id
        self.configDir = configDir
    }
}

/// 호출자가 청하는 관측 깊이. 판정기는 carry 에 따라 낮출 수만 있고 올리지 않는다.
package enum LoginProbeDepth: Sendable, Comparable {
    case presence, credential, remote
}

package struct LoginRequest: Sendable {
    package let subject: LoginSubject
    package let depth: LoginProbeDepth
    /// 이 id 에 대해 호출자가 들고 있던 carry. 처음이면 nil.
    package let previous: LoginCarry?

    package init(subject: LoginSubject, depth: LoginProbeDepth, previous: LoginCarry?) {
        self.subject = subject
        self.depth = depth
        self.previous = previous
    }
}

/// 선 위 값 영역. 원시값이 곧 관측 파일에 실리는 문자열이다.
package enum LoginToken: String, Sendable, CaseIterable {
    case ok
    case loggedOut = "logged_out"
    case revoked
    case misconfigured
}

enum LoginVerdict: Sendable, Equatable {
    case ok(OkBasis)
    /// 슬롯 없음(재질의 포함), 평문 저장소 없음.
    case loggedOut
    case revoked(RevokedBasis)
    case misconfigured(InvalidSubject)
    /// 선에 오르지 않는다. carry 가 이전 토큰을 잇는다.
    case unobserved(UnobservedReason)
}

enum OkBasis: Sendable, Equatable {
    case remoteConfirmed
    case localCredential(LocalLimit, horizonPassed: Bool)
    case presenceOnly(PresenceReason)
    case plaintextStore
}

/// 자격 깊이에서 멈춘 이유. 원격 확인이 없었거나 결론을 내지 못한 경우를 모두 든다.
enum LocalLimit: Sendable, Equatable {
    case remoteNotRequested, remoteHeld, remoteSpacing, scopeLacksProfile, accessTokenNearExpiry
    case remoteForbidden, remoteThrottled(retryAfterSeconds: Int?), redirectRefused
    case remoteUnavailable(status: Int), remoteTransport(TransportKind), remoteCancelled
    case raceWithLiveSession, remote401Unconfirmed, remoteSystemic401
}

enum PresenceReason: Sendable, Equatable {
    case depthRequested
    case readFailed(ReadFailure)
    case credentialUnrecognized
    case readSuspended
}

enum ReadFailure: Sendable, Equatable {
    case locked, timedOut
    /// security 자식의 exit 36. 잠금은 spawn 전에 걸러지므로 잠금과 다르다.
    case interactionNotAllowed
    case commandFailed(exitCode: Int32)
    case nativeFailure(OSStatus)
    case emptyResult
    /// ACL 사전 검사가 읽기를 막았다. spawn 하지 않았다.
    case untrustedAccess

    /// 명령이나 API 가 돌려준 숫자. 로그에만 쓴다.
    var code: Int32? {
        switch self {
        case .commandFailed(let exitCode):
            return exitCode
        case .nativeFailure(let status):
            return status
        case .locked, .timedOut, .interactionNotAllowed, .emptyResult, .untrustedAccess:
            return nil
        }
    }
}

/// 자격 읽기가 실패한 종류. 원시값이 곧 원장·수집 상태 파일·로그에 실리는 철자다.
enum CredentialReadFailureKind: String, CaseIterable, Equatable, Sendable {
    case untrustedAccess = "untrusted-access"
    case interactionNotAllowed = "interaction-not-allowed"
    case timedOut = "timed-out"
    case keychainLocked = "keychain-locked"
    case commandFailed = "command-failed"
    case nativeFailure = "native-failure"
    case emptyResult = "empty-result"
    // 아래 셋은 사용량 수집만 낸다.
    case entryMissing = "entry-missing"
    case slotUnresolved = "slot-unresolved"
    case unrecognized

    init(_ failure: ReadFailure) {
        switch failure {
        case .locked: self = .keychainLocked
        case .timedOut: self = .timedOut
        case .interactionNotAllowed: self = .interactionNotAllowed
        case .commandFailed: self = .commandFailed
        case .nativeFailure: self = .nativeFailure
        case .emptyResult: self = .emptyResult
        case .untrustedAccess: self = .untrustedAccess
        }
    }

    /// macOS 가 접근을 거부했는가. 곧바로 다시 읽어도 결과가 같으므로 이 둘만 읽기를 보류한다.
    var isDenial: Bool {
        switch self {
        case .untrustedAccess, .interactionNotAllowed:
            return true
        case .timedOut, .keychainLocked, .commandFailed, .nativeFailure, .emptyResult,
             .entryMissing, .slotUnresolved, .unrecognized:
            return false
        }
    }
}

enum RevokedBasis: Sendable, Equatable {
    /// CC 가 쓰는 죽은 표시 3중.
    case cliMarkedDead
    /// 같은 토큰에 대한 두 번의 401 이 확인되고 계통적 401 차단기를 통과했다.
    case remote401Confirmed
}

enum InvalidSubject: Sendable, Equatable {
    case empty, whitespaceOnly, notAbsolute
}

enum UnobservedReason: Sendable, Equatable {
    case keychainUnavailable
    case plaintextUnknown
    case deadlineExceeded
    case cancelled
    case keychainWedged(since: Date)
}

/// 전송 오류의 닫힌 부류. 원 오류 값은 싣지 않는다.
enum TransportKind: Sendable, Equatable {
    case timedOut, cannotConnect, connectionLost, dnsFailure, notConnected, secureConnectionFailed, other
}

package struct LoginJudgment: Sendable, Equatable {
    package let subject: LoginSubject
    let slotService: String?
    let verdict: LoginVerdict
    package let observedAt: Date
    /// 저장된 expiresAt(ms). L2 가 살아 있는 모양을 투영했을 때만 값이 있다.
    let generation: Int64?
    /// 이번 호출에서 이 주체로 실제 송신한 마지막 시각. 송신이 없었으면 nil.
    let remoteAttemptAt: Date?
    package let carry: LoginCarry

    init(subject: LoginSubject, slotService: String?, verdict: LoginVerdict, observedAt: Date,
         generation: Int64?, remoteAttemptAt: Date?, carry: LoginCarry) {
        self.subject = subject
        self.slotService = slotService
        self.verdict = verdict
        self.observedAt = observedAt
        self.generation = generation
        self.remoteAttemptAt = remoteAttemptAt
        self.carry = carry
    }
}
