import Foundation

/// 계정 디렉터리를 무인 경로에서 빼앗을 수 있는 동사. 셋 다 같은 판정을 쓴다 — 재바인딩은 그
/// 디렉터리의 자격 증명을 바꾸고, 드레인과 은퇴는 그 디렉터리를 쓰던 계보를 끊는다.
enum DirectoryMutationVerb: String, CaseIterable, Sendable {
    case rebind
    case drain
    case retire
}

/// 가드 판정.
enum DirectoryMutationVerdict: Equatable, Sendable {
    case allow
    /// 살아 있는 임대가 이 디렉터리를 쥐고 있다. 어느 계보인지 싣는다.
    case refusedLiveLease(lineage: String)
    /// 임대 표를 판정할 수 없어 모든 변형을 거절한다.
    case refusedUndecidable(LeaseTableFault)
}

/// 살아 있는 임대를 쥔 디렉터리의 변형을 막는다.
///
/// 판정 시점마다 표를 새로 읽는다. 임대는 무인 실행이 기동하는 순간 생기므로, 캐시한 표로
/// 허용하면 그 사이에 부여된 임대를 못 본다. 판정과 변형 사이의 창은 남는다 — 기록자가 이쪽의
/// 락을 잡지 않으므로 이 가드가 닫을 수 있는 창이 아니다.
struct DirectoryMutationGuard: Sendable {
    let reader: LeaseTableReader
    let probe: any ProcessProbing

    init(reader: LeaseTableReader, probe: any ProcessProbing = SystemProcessProbe()) {
        self.reader = reader
        self.probe = probe
    }

    func admit(_ verb: DirectoryMutationVerb, directory: URL) -> DirectoryMutationVerdict {
        switch reader.read() {
        case .undecidable(let fault):
            return .refusedUndecidable(fault)
        case .table(let leases):
            for lease in leases where LeaseDirectoryMatch.isSameDirectory(lease.configDir, directory) {
                if LeaseLiveness.isLive(lease, probe: probe) {
                    return .refusedLiveLease(lineage: lease.lineage)
                }
            }
            return .allow
        }
    }
}
