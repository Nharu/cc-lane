import Foundation
import os

// 상주 판정 발행의 입구 둘.
//
// `start` 는 수명 잠금을 얻고 원장을 적재해 루프를 띄운다. 조립·발행·실행 줄·로그·종료는 모두 호출자가
// 넘긴다 — 이 모듈은 판정기와 사용량 수집기를 만드는 쪽을 이름으로 부르지 않는다. 수집 작업은 조립이 판정기와
// 함께 실어 오고, 수집 회차의 계정은 발행기와 같은 인벤토리에서 읽는다. `snapshot` 은 수동 발행이 같은 null
// 규칙으로 원장을 읽는 입구이고 원장에 쓰지 않는다.

package enum LoginFeed {
    /// 기동 전 검사의 결과. 대체면 조립하지 않는 수명이다.
    package enum O7: Sendable {
        case absent
        case fallback
    }

    /// 수명 잠금 파일 이름. 사용량 파일과 같은 상태 디렉터리에 둔다.
    static let lockFileName = "publish-agent.lock"

    /// 떠 있는 수명. 이 값이 살아 있는 동안 수명 잠금을 쥔다.
    package final class Lifetime: Sendable {
        let lock: LoginFeedLock
        let loop: LoginFeedLoop

        init(lock: LoginFeedLock, loop: LoginFeedLoop) {
            self.lock = lock
            self.loop = loop
        }
    }

    /// 잠금을 얻지 못하면 실행 줄 `1` 을 남기고 `exit(1)` 을 부른 뒤 nil 을 낸다. 그때는 원장도 조립도
    /// 건드리지 않는다.
    package static func start(environment: UsageEnvironment,
                              assemble: @escaping @Sendable () throws -> LoginFeedAssembly,
                              o7: O7,
                              userEnvironmentSet: Bool,
                              publish: @escaping @Sendable (UsageLoginSource) -> Int32,
                              runLine: @escaping @Sendable (Int32) -> Void,
                              log: @escaping @Sendable (String) -> Void,
                              exit: @escaping @Sendable (Int32) -> Void) -> Lifetime? {
        start(environment: environment, assemble: assemble, policy: LoginJudgePolicy(), o7: o7,
              userEnvironmentSet: userEnvironmentSet, publish: publish, runLine: runLine, log: log, exit: exit,
              clocks: .system(), write: LoginFeedLedger.durableWrite, pacing: .dispatch,
              lockBudget: LoginFeedSchedule.lockBudget)
    }

    static func start(environment: UsageEnvironment,
                      assemble: @escaping @Sendable () throws -> LoginFeedAssembly,
                      policy: LoginJudgePolicy?,
                      o7: O7,
                      userEnvironmentSet: Bool,
                      publish: @escaping @Sendable (UsageLoginSource) -> Int32,
                      runLine: @escaping @Sendable (Int32) -> Void,
                      log: @escaping @Sendable (String) -> Void,
                      exit: @escaping @Sendable (Int32) -> Void,
                      clocks: LoginFeedClocks,
                      write: @escaping @Sendable (Data, URL) throws -> Void,
                      pacing: LoginFeedPacing,
                      lockBudget: Duration,
                      readFailure: @escaping @Sendable (String) -> Void = LoginFeedReadLog.system) -> Lifetime? {
        let directory = environment.usageDirectory
        let lockFile = directory.appendingPathComponent(lockFileName, isDirectory: false)
        guard (try? StoreIO.ensureDirectory(at: directory)) != nil,
              let lock = LoginFeedLock.acquire(at: lockFile, budget: lockBudget) else {
            runLine(1)
            exit(1)
            return nil
        }
        let publisher = UsagePublisher(environment: environment, publishIntervalSeconds: PublishSchedule.intervalSeconds)
        let wiring = LoginFeedWiring(
            clocks: clocks,
            inventory: { subjects(publisher) },
            publish: publish,
            runLine: runLine,
            log: log,
            readFailure: readFailure,
            exit: exit,
            write: write,
            ledgerFile: LoginFeedLedger.file(in: directory),
            assemble: assemble,
            publishRequest: { PublishRequest.token(directory: directory) },
            readRetries: { ReadRetryRequest.live(directory: directory, now: $0) },
            collectionAccounts: { try? publisher.inventoryAccounts() })
        let loop = LoginFeedLoop(wiring: wiring, policy: policy, o7Fallback: o7 == .fallback,
                                 userEnvironmentSet: userEnvironmentSet, pacing: pacing)
        loop.start()
        return Lifetime(lock: lock, loop: loop)
    }

    /// 수동 발행의 `login` 출처. 원장을 읽기만 한다.
    package static func snapshot(environment: UsageEnvironment, now: Date) -> UsageLoginSource {
        let publisher = UsagePublisher(environment: environment, publishIntervalSeconds: PublishSchedule.intervalSeconds)
        let load = LoginFeedLedger.load(from: LoginFeedLedger.file(in: environment.usageDirectory), loadedAt: now)
        return LoginFeedSnapshot.source(subjects: subjects(publisher) ?? [], entries: load.contents.entries, now: now,
                                        allNull: false)
    }

    /// 인벤토리 행을 축자 `config_dir` 그대로 판정 대상으로. 읽을 수 없으면 nil.
    static func subjects(_ publisher: UsagePublisher) -> [LoginSubject]? {
        guard let accounts = try? publisher.inventoryAccounts() else { return nil }
        return accounts.map { LoginSubject(id: $0.id, configDir: $0.configDir) }
    }
}

/// 판정이 자격을 읽지 못한 기록. 고정 문구와 계정 id·실패 종류만 싣는다.
enum LoginFeedReadLog {
    static let subsystem = "cc-lane.login-feed"
    private static let logger = Logger(subsystem: subsystem, category: "reader")

    static func failed(_ id: String, _ kind: CredentialReadFailureKind) -> String {
        "read-failed \(id) kind=\(kind.rawValue)"
    }

    /// 프로덕션 기록. `log show` 가 기본으로 보이는 수준이고, 줄에 비밀이 없어 공개로 남긴다.
    static let system: @Sendable (String) -> Void = { line in
        logger.notice("\(line, privacy: .public)")
    }
}
