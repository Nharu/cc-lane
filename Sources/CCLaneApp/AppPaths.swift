import Foundation
import CCLaneKit

/// 앱의 조립 지점이 실제 경로를 해소한 결과.
///
/// 엔진은 자기 루트를 해석하지 않으므로 그 일은 실행 타깃이 한다. 앱 타깃은 가드 플러그인이
/// 붙지 않아 진짜 홈 디렉터리 API 를 쓸 수 있다 — 설정·vault·keychain 경로는 그것으로 얻고,
/// 사용량 파일은 계약이 환경 변수로 정의하므로 환경에서 얻는다.
struct AppPaths {
    let env: EngineEnv
    let auditLogFile: URL
    let configFile: URL
    let usageFile: URL?
    /// 사람이 쓰는 리셋권 기록. CLI 와 같은 해석으로 인벤토리 옆에 두며, 풀지 못하면 `nil` 이고 리셋권 메뉴가 꺼진다.
    let resetPassFile: URL?
    /// cc-cmds 상태 디렉터리. 틱이 이 경로를 보아 cc-cmds 가 없는 기기인지 판정한다. `resetPassFile` 과 같은 해석이며,
    /// 풀지 못하면 `nil` 이고 판정은 있음이다.
    let ccCmdsStateDirectory: URL?
    /// 인벤토리 환경. 틱이 이것으로 계정마다 산 임대 수를 센다. `resetPassFile` 과 같은 해석이며, 풀지 못하면 `nil` 이고
    /// 실행 수 줄이 없다.
    let inventory: InventoryEnvironment?
    let keychainPath: String
    let keychainAccount: String
    /// 앱이 자기 번들의 CLI 로 맞추는 링크. 셸 쪽 적용·프로브의 기본 `--bin-dir` 도 같은 홈에서 낸다.
    let cliLinkFile: URL

    static func resolve(environment: [String: String]) -> AppPaths {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let ccLane = home.appendingPathComponent(".claude-cc", isDirectory: true)
        let cciLane = home.appendingPathComponent(".claude-cci", isDirectory: true)
        let stateHome: URL
        if let xdg = environment["XDG_STATE_HOME"], !xdg.isEmpty {
            stateHome = URL(fileURLWithPath: xdg, isDirectory: true)
        } else {
            stateHome = home.appendingPathComponent(".local/state", isDirectory: true)
        }
        let env = EngineEnv(
            vaultRoot: ccLane.appendingPathComponent("vault", isDirectory: true),
            runStateRoot: stateHome.appendingPathComponent("cc-cmds/run", isDirectory: true),
            laneConfigRoots: [LaneID.cc.rawValue: ccLane, LaneID.cci.rawValue: cciLane])
        let usageEnvironment = try? UsageEnvironment.resolve(home: environment["HOME"],
                                                             xdgConfigHome: environment["XDG_CONFIG_HOME"],
                                                             xdgStateHome: environment["XDG_STATE_HOME"])
        return AppPaths(
            env: env,
            auditLogFile: AppLayout.auditLogFile(env: env),
            configFile: ccLane.appendingPathComponent(AppLayout.configFileName),
            usageFile: UsageSnapshotReader.defaultPath(environment: environment),
            resetPassFile: usageEnvironment?.resetPassFile,
            ccCmdsStateDirectory: usageEnvironment?.inventory.ccCmdsStateDirectory,
            inventory: usageEnvironment?.inventory,
            keychainPath: home.appendingPathComponent("Library/Keychains/login.keychain-db").path,
            keychainAccount: NSUserName(),
            cliLinkFile: home.appendingPathComponent(".local/bin/cc-lane"))
    }
}
