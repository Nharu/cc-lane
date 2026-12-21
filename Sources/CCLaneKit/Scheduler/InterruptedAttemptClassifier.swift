import Foundation

/// 풀리지 않은 `attempting` 의 분류.
enum InterruptedAttempt: Sendable, Equatable {
    /// 백업이 없거나 이 시도의 것이 아니다. 변형이 쓰기에 이르지 않았다.
    case unwritten
    /// 백업이 맞고, 문서·풀·신원이 모두 대상으로 착지했다.
    case landed(generationAfter: Int64)
    /// 백업이 맞고, 문서 세대가 롤백이 적어 둔 세대다.
    case rolledBack
    /// 그 밖. 레인이 어디에 있는지 판정할 수 없다.
    case undetermined(String)
}

/// 시작할 때 봉투에 남은 `attempting` 을 레인 `cc` 의 리바인드 백업으로 분류한다.
///
/// 볼트 파일 읽기만 한다 — API 호출도 fork 도 없다. 맹목적인 재시도는 변형이 주입 뒤·문서 재작성
/// 전에 죽었을 때 대상의 토큰을 출발 계정의 파킹 슬롯에 넣으므로, 착지도 깨끗한 되돌림도 증명하지
/// 못한 경우는 사람이 레인을 볼 때까지 래치한다.
struct InterruptedAttemptClassifier: Sendable {
    let env: EngineEnv

    init(env: EngineEnv) {
        self.env = env
    }

    private var store: AccountSnapshotStore { AccountSnapshotStore(layout: env.vault) }

    func classify(_ row: AttemptingRow) -> InterruptedAttempt {
        let url = RebindBackup.file(in: env.vault, lane: .cc)
        guard FileManager.default.fileExists(atPath: url.path) else { return .unwritten }
        let backup: RebindBackup
        do {
            guard let decoded = RebindBackup.decode(try VaultFileIO.read(url)), decoded.lane == .cc else {
                return .undetermined("backup_corrupt")
            }
            backup = decoded
        } catch {
            return .undetermined("backup_unreadable")
        }
        guard backup.previousSlug.rawValue == row.fromSlug, backup.targetSlug.rawValue == row.target,
              backup.generationBefore == Int64(row.laneGeneration) else {
            return .unwritten
        }

        let document: JSONObject
        do {
            document = try LaneDocumentIO.read(try env.laneConfig(LaneID.cc.rawValue).documentFile)
        } catch {
            return .undetermined("document_unreadable")
        }
        let generation = LaneGenerationWriter.laneGeneration(of: document)

        if let restored = backup.restoredGeneration, generation == restored {
            return .rolledBack
        }
        // 롤백이 쓰기를 시작하고 끝내지 못했다. 문서와 풀이 아직 대상으로 착지한 모양이어도 라이브 슬롯은 이미
        // 이전 계정 것일 수 있으므로 착지로 세지 않는다.
        if backup.phase == .restoring {
            return .undetermined("rollback_in_progress")
        }
        if generation == backup.generationAfter {
            guard let pool = try? store.loadPool() else { return .undetermined("pool_unreadable") }
            guard let binding = pool.bindings.first(where: { $0.lane == LaneID.cc.rawValue }),
                  binding.slug == row.target, binding.generation == backup.generationAfter else {
                return .undetermined("pool_not_landed")
            }
            let documentUuid = LaneDocumentIO.accountUuid(of: document)
            guard store.snapshotExists(slug: backup.targetSlug),
                  let snapshot = try? store.load(slug: backup.targetSlug),
                  !documentUuid.isEmpty,
                  LaneDocumentIO.accountUuid(of: snapshot.restore(into: JSONObject())) == documentUuid else {
                return .undetermined("identity_mismatch")
            }
            return .landed(generationAfter: backup.generationAfter)
        }
        return .undetermined("generation_unexplained")
    }

    /// 분류를 봉투에 반영한다. 판정할 수 없는 경우는 봉투를 건드리지 않는다 — 래치가 맡는다.
    ///
    /// 실행 중인 프로세스는 자기 행을 스왑으로 세지 않는다. 행이 스왑으로 세어지는 것은 여기,
    /// 시작할 때뿐이다.
    static func apply(_ verdict: InterruptedAttempt, of row: AttemptingRow, to envelope: inout TimingEnvelope) {
        switch verdict {
        case .unwritten, .rolledBack:
            envelope.startCooldown(at: row.atEpoch)
            envelope.bumpTargetBackoff(row.target, now: row.atEpoch)
            envelope.attempting = nil
        case .landed(let generationAfter):
            envelope.recordSwap(from: row.fromSlug, to: row.target, generation: Int(generationAfter), at: row.atEpoch)
            envelope.attempting = nil
        case .undetermined:
            break
        }
    }

    /// 래치의 증거 키. 같은 행은 같은 키라, 같은 프로세스에서 두 번 걸어도 사건은 하나다.
    static func evidenceKey(_ row: AttemptingRow) -> String {
        "interrupted_mutation:\(row.target):\(row.laneGeneration):\(row.atEpoch)"
    }
}
