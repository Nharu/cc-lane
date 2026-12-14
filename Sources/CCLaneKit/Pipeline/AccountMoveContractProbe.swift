import Foundation
import os

/// 설치된 Claude Code 가 계정 이동 승인을 읽는지의 판정.
///
/// 감사 행에는 원시 값을 그대로 싣는다.
enum AccountMoveContractVerdict: String, Sendable, Equatable {
    /// 창 기전이 있고 승인 열쇠를 계정·조직 uuid 로 조립한다.
    case intact
    /// 창 기전은 있는데 승인 읽기 자리에 열쇠 조립이 없거나, 승인 이름이 실행 파일에서 사라졌다.
    case broken
    /// 창 기전 자체가 없다. 확인 창이 뜨지 않는 버전이다.
    case holdAbsent
    /// 실행 파일을 찾지 못했거나 Mach-O 로 읽지 못했다.
    case unreadable
    /// 창 기전은 있고 승인 이름도 남아 있지만, 소스 텍스트가 없어 승인 열쇠 조립을 확인할 수 없다.
    case undetermined
}

/// 검사 한 번의 결과.
struct AccountMoveContractCheck: Equatable, Sendable {
    let verdict: AccountMoveContractVerdict
    /// 실제 경로의 `versions/<버전>` 성분. 없으면 `unknown`.
    let version: String
    /// 이 프로세스에서 이 기억 열쇠를 처음 봤는가.
    let isFirstSight: Bool
}

/// 검사기가 닿는 파일 시스템. 테스트가 바이트 픽스처를 넣을 수 있게 닫힘으로 연다.
struct AccountMoveContractFileSystem: Sendable {
    /// 일반 실행 파일 정보. 크기와 수정 시각.
    struct Identity: Equatable, Sendable {
        let size: Int64
        let modified: Double
    }

    /// 경로가 실행 가능한 일반 파일인지(링크는 따라간다).
    let isExecutableFile: @Sendable (String) -> Bool
    /// 링크를 푼 실제 경로.
    let resolve: @Sendable (String) -> String
    /// 실제 경로의 크기와 수정 시각. 못 읽으면 `nil`.
    let identity: @Sendable (String) -> Identity?
    /// 실제 경로의 바이트. 못 읽으면 `nil`.
    let read: @Sendable (String) -> Data?

    /// 이 기기의 파일 시스템. 바이트는 메모리 매핑으로 읽는다.
    static let system = AccountMoveContractFileSystem(
        isExecutableFile: { path in
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue
            else { return false }
            return FileManager.default.isExecutableFile(atPath: path)
        },
        resolve: { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path },
        identity: { path in
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
                  let size = (attributes[.size] as? NSNumber)?.int64Value,
                  let modified = attributes[.modificationDate] as? Date
            else { return nil }
            return Identity(size: size, modified: modified.timeIntervalSince1970)
        },
        read: { try? Data(contentsOf: URL(fileURLWithPath: $0), options: .alwaysMapped) })
}

/// 설치된 `claude` 실행 파일을 정적으로 훑어 승인 계약이 살아 있는지 판정한다.
///
/// 실행 파일은 ``ClaudeBinaryCandidates`` 의 첫 일반 실행 파일이고 로그인 셸에 묻지 않는다. 판정은 (실제 경로,
/// 크기, 수정 시각) 열쇠로 기억해 같은 파일을 다시 훑지 않는다. 읽지 못한 판정은 (실제 경로 또는 「없음」)
/// 열쇠로 기억한다.
///
/// 판정은 이 순서로 정한다.
/// 1. 4 바이트 미만이거나 첫 네 바이트가 Mach-O 매직이 아니면 `unreadable`.
/// 2. 창 기전 표지가 하나도 없으면 `holdAbsent`.
/// 3. 승인 읽기 자리 표지가 있으면(소스 텍스트 형태) 근접 조립 검사로 `intact` 또는 `broken`.
/// 4. 표지가 없고 승인 이름이 바이트 어디에도 없으면 `broken`.
/// 5. 표지가 없고 승인 이름이 남아 있으면(소스 텍스트 없는 형태) `undetermined`.
///
/// 수십~수백 MB 를 훑으므로 호출한 스레드를 그만큼 쓴다. 메인 스레드나 협력 풀 위에서 부르지 않는다.
final class AccountMoveContractProbe: Sendable {
    /// 승인 열쇠를 읽는 자리의 표지.
    static let approvalsMarker = Data("approvedAccountMoves?.[".utf8)
    /// 승인 이름. 소스 텍스트가 없는 형태에도 식별자 이름으로 남는다.
    static let approvalsName = Data("approvedAccountMoves".utf8)
    /// 승인 열쇠 조립의 두 조각. 표지 앞뒤 ``window`` 바이트 안에 함께 있어야 한다.
    static let accountMarker = Data(".accountUuid}:${".utf8)
    static let organizationMarker = Data(#".organizationUuid??""}"#.utf8)
    /// 창 기전의 표지. 하나라도 있으면 기전이 있다.
    static let holdMarkers = [Data("sessionOwnerHold".utf8), Data("tengu_serene_hammock".utf8)]
    /// 근접 창의 반폭.
    static let window = 256
    /// Mach-O 와 범용 바이너리의 첫 네 바이트.
    static let machMagics: [[UInt8]] = [
        [0xfe, 0xed, 0xfa, 0xcf], [0xcf, 0xfa, 0xed, 0xfe], [0xfe, 0xed, 0xfa, 0xce], [0xce, 0xfa, 0xed, 0xfe],
        [0xca, 0xfe, 0xba, 0xbe], [0xbe, 0xba, 0xfe, 0xca],
    ]

    private let fileSystem: AccountMoveContractFileSystem
    private let memo = OSAllocatedUnfairLock(initialState: [String: AccountMoveContractVerdict]())

    init(fileSystem: AccountMoveContractFileSystem = .system) {
        self.fileSystem = fileSystem
    }

    /// 홈 아래 후보에서 실행 파일을 골라 판정한다.
    func check(home: String) -> AccountMoveContractCheck {
        guard let candidate = ClaudeBinaryCandidates.candidates(home: home).first(where: fileSystem.isExecutableFile)
        else { return remember(key: "unreadable|none", verdict: .unreadable, version: "unknown") }
        let path = fileSystem.resolve(candidate)
        let version = Self.version(ofResolvedPath: path)
        let unreadableKey = "unreadable|\(path)"
        guard let identity = fileSystem.identity(path) else {
            return remember(key: unreadableKey, verdict: .unreadable, version: version)
        }
        let fileKey = "file|\(path)|\(identity.size)|\(identity.modified)"
        if let known = memo.withLock({ $0[fileKey] }) {
            return AccountMoveContractCheck(verdict: known, version: version, isFirstSight: false)
        }
        guard let bytes = fileSystem.read(path) else {
            return remember(key: unreadableKey, verdict: .unreadable, version: version)
        }
        let verdict = Self.classify(bytes)
        let key = verdict == .unreadable ? unreadableKey : fileKey
        let first = memo.withLock { table -> Bool in
            let first = table[key] == nil
            table[key] = verdict
            table[fileKey] = verdict
            return first
        }
        return AccountMoveContractCheck(verdict: verdict, version: version, isFirstSight: first)
    }

    private func remember(key: String, verdict: AccountMoveContractVerdict, version: String)
        -> AccountMoveContractCheck
    {
        let first = memo.withLock { table -> Bool in
            let first = table[key] == nil
            table[key] = verdict
            return first
        }
        return AccountMoveContractCheck(verdict: verdict, version: version, isFirstSight: first)
    }

    /// 실제 경로에서 `versions` 성분 다음 성분. 없으면 `unknown`.
    static func version(ofResolvedPath path: String) -> String {
        let components = path.split(separator: "/").map(String.init)
        guard let index = components.lastIndex(of: "versions"), index + 1 < components.count else { return "unknown" }
        return components[index + 1]
    }

    /// 바이트의 판정.
    static func classify(_ bytes: Data) -> AccountMoveContractVerdict {
        guard bytes.count >= 4, machMagics.contains(Array(bytes.prefix(4))) else { return .unreadable }
        guard holdMarkers.contains(where: { bytes.range(of: $0) != nil }) else { return .holdAbsent }
        if bytes.range(of: approvalsMarker) != nil {
            return hasApprovalKeyAssembly(bytes) ? .intact : .broken
        }
        return bytes.range(of: approvalsName) == nil ? .broken : .undetermined
    }

    /// 승인 표지마다 앞뒤 창 안에 두 조각이 함께 있는 자리가 있는가.
    static func hasApprovalKeyAssembly(_ bytes: Data) -> Bool {
        var searchStart = bytes.startIndex
        while let hit = bytes.range(of: approvalsMarker, in: searchStart..<bytes.endIndex) {
            let lower = max(bytes.startIndex, hit.lowerBound - window)
            let upper = min(bytes.endIndex, hit.upperBound + window)
            let span = lower..<upper
            if bytes.range(of: accountMarker, in: span) != nil, bytes.range(of: organizationMarker, in: span) != nil {
                return true
            }
            searchStart = hit.lowerBound + 1
        }
        return false
    }
}
