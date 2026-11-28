import Foundation

/// 이 기기에 cc-cmds 상태가 있는지의 판정. 표시에만 쓴다.
///
/// cc-cmds 상태 디렉터리를 **따라가지 않고**(`lstat`) 보아 「없음(ENOENT)」일 때만 ``absent`` 다. 디렉터리·심볼릭
/// 링크·일반 파일·기타 파일·조회 실패는 모두 ``present`` 다 — 애매하면 있음으로 접어, 판정이 틀려도 지금 표시가
/// 그대로 남을 뿐 정보가 사라지지 않게 한다.
///
/// 차용 허용·대여 결정·사용량 발행은 이 판정을 읽지 않는다. 그 경로들은 임대 표 디렉터리가 없으면 빈 표로 읽고,
/// 그 판독은 cc-cmds 라우터의 판독과 같다. 판정은 조립 지점이 상태 디렉터리 경로로 한 번 하고 값을 넘긴다.
package enum CCCmdsPresence: Equatable, Sendable {
    case present
    case absent

    package static func probe(stateDirectory: URL) -> CCCmdsPresence {
        switch FileNode.at(stateDirectory) {
        case .absent:
            return .absent
        case .directory, .symlink, .regularFile, .other, .unreadable:
            return .present
        }
    }
}
