import Foundation

/// 한 번의 신선 패스에서 읽은 레인 사실. 레거시 판독이 같은 패스에 들어 있다.
struct LaneBindingPass: Sendable, Equatable {
    let pool: PoolFacts
    let cc: LaneBindingFacts
    let cci: LaneBindingFacts
    /// 레인 `cc` 문서의 레거시 generation 관측. 제출 관문의 마지막 비교가 이 값을 기준으로 삼는다.
    let legacy: Result<LegacyGenerationReading, LegacyInterlockFault>
    /// 레인 `cc` 의 설정 문서. 모르는 레인이면 `nil`.
    let ccDocumentFile: URL?
}

/// 볼트 풀과 레인 문서에서 두 레인의 바인딩을 읽는다.
///
/// 바인딩과 세대는 리바인드 메커니즘의 `observe` 와 같은 출처·같은 규칙으로 읽는다 — 조정자가
/// `.expect` 를 잠금 아래에서 다시 비교할 때 쓰는 값이 바로 그것이다. 레거시 판독도 같은 패스에서
/// 잡는다. 두 판독 사이의 비교 하나가 인터록의 전부라, 레거시 판독을 제출 직전에 따로 하면 결정 창
/// 대부분을 놓친다.
struct LaneBindingReader: Sendable {
    let env: EngineEnv
    let interlock: LegacyCoexistenceInterlock

    init(env: EngineEnv, interlock: LegacyCoexistenceInterlock) {
        self.env = env
        self.interlock = interlock
    }

    private var store: AccountSnapshotStore { AccountSnapshotStore(layout: env.vault) }

    func read() -> LaneBindingPass {
        let ccDocument = try? env.laneConfig(LaneID.cc.rawValue).documentFile
        let legacy: Result<LegacyGenerationReading, LegacyInterlockFault>
        if let ccDocument {
            legacy = interlock.observe(documentFile: ccDocument)
        } else {
            legacy = .failure(.documentUnreadable(path: ""))
        }

        let pool: PoolFile
        do {
            pool = try store.loadPool()
        } catch {
            let reason = "pool_unreadable: \(error)"
            return LaneBindingPass(pool: .unreadable, cc: .unreadable(reason), cci: .unreadable(reason),
                                   legacy: legacy, ccDocumentFile: ccDocument)
        }
        let lanes: Set<String> = [LaneID.cc.rawValue, LaneID.cci.rawValue]
        let laneBindings = Set(pool.bindings.filter { lanes.contains($0.lane) }.map(\.slug))
        return LaneBindingPass(pool: .present(slugs: Set(pool.accounts.map(\.slug)), laneBindings: laneBindings),
                               cc: lane(.cc, in: pool), cci: lane(.cci, in: pool),
                               legacy: legacy, ccDocumentFile: ccDocument)
    }

    /// 레인 하나. 문서 세대는 메커니즘 `observe` 와 같은 값이다.
    func lane(_ lane: LaneID, in pool: PoolFile) -> LaneBindingFacts {
        guard let binding = pool.bindings.first(where: { $0.lane == lane.rawValue }) else { return .unbound }
        let documentFile: URL
        do {
            documentFile = try env.laneConfig(lane.rawValue).documentFile
        } catch {
            return .unreadable("unknown_lane")
        }
        let document: JSONObject
        do {
            document = try LaneDocumentIO.read(documentFile)
        } catch {
            return .unreadable("document_unreadable: \(error)")
        }
        let documentUuid = LaneDocumentIO.accountUuid(of: document)
        return .bound(LaneBound(slug: binding.slug,
                                laneGeneration: Int(LaneGenerationWriter.laneGeneration(of: document)),
                                documentAccountUuid: documentUuid.isEmpty ? nil : documentUuid,
                                snapshotAccountUuid: snapshotUuid(binding.slug)))
    }

    /// 바인딩된 슬러그의 볼트 스냅숏 uuid. 슬러그가 아니거나 스냅숏이 없거나 읽지 못하면 `nil`.
    func snapshotUuid(_ raw: String) -> String? {
        guard let slug = AccountSlug(raw), store.snapshotExists(slug: slug),
              let snapshot = try? store.load(slug: slug) else { return nil }
        let uuid = LaneDocumentIO.accountUuid(of: snapshot.restore(into: JSONObject()))
        return uuid.isEmpty ? nil : uuid
    }
}
