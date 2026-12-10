import Foundation

/// 인벤토리 CLI 가 쓰는 주입 경로.
///
/// **엔진은 자기 루트를 스스로 해석하지 않는다 — 주입받는다**(``EngineEnv`` 와 같은 이유). 프로세스
/// 환경을 읽는 일은 실행 타깃의 조립 지점에만 있고, 여기 있는 ``resolve(home:xdgConfigHome:xdgStateHome:)``
/// 는 그 조립 지점이 읽어 온 문자열을 받아 계산만 하는 순수 함수다. 시험은 임시 디렉터리를 넘기므로
/// 어떤 경로도 사용자의 실제 인벤토리·설정 디렉터리에 닿지 않는다.
///
/// `home` 을 URL 이 아니라 **축자 문자열**로 드는 이유: 불변식 접두 `home + "/.claude-"` 가 라우터의
/// `${HOME}/.claude-` 와 바이트로 같아야 한다. URL 을 거치면 표준화가 끼어들 자리가 생기고, 그러면
/// 기록자가 통과시킨 파일을 라우터가 거부하거나 그 반대가 된다.
package struct InventoryEnvironment: Sendable, Equatable {
    /// 사용자의 홈. 절대 경로이고 `/` 로 끝나지 않는다.
    package let home: String
    /// `${XDG_CONFIG_HOME:-$HOME/.config}/cc-lane/accounts.json`.
    package let inventoryFile: URL
    /// `${XDG_STATE_HOME:-$HOME/.local/state}/cc-cmds/pace/leases` — 기기 전역 임대 표. 읽기만 한다.
    package let leasesDirectory: URL
    /// `${XDG_STATE_HOME:-$HOME/.local/state}/cc-lane/leases` — cc-lane 이 소유하는 실행 임대 표.
    ///
    /// cc-cmds 의 상태 디렉터리 밖에 있다. 라우터 임대 표와 달리 cc-lane 이 쓰고 지운다.
    package let runnerLeasesDirectory: URL

    /// `runnerLeasesDirectory` 를 주지 않으면 `leasesDirectory` 의 형제 `runner-leases` 로 정한다 —
    /// 임시 디렉터리를 넘긴 시험이 실행 임대 표까지 그 안에 두게 하려는 기본값이다.
    package init(home: String, inventoryFile: URL, leasesDirectory: URL, runnerLeasesDirectory: URL? = nil) {
        self.home = home
        self.inventoryFile = inventoryFile
        self.leasesDirectory = leasesDirectory
        self.runnerLeasesDirectory = runnerLeasesDirectory
            ?? leasesDirectory.deletingLastPathComponent().appendingPathComponent("runner-leases", isDirectory: true)
    }

    /// 조립 지점이 읽은 세 환경 값으로 경로를 계산한다.
    ///
    /// 빈 문자열 XDG 는 셸의 `:-` 와 같이 미설정으로 본다. 홈이 비었거나 상대 경로이거나 `/` 로
    /// 끝나면 거부한다 — 마지막 경우를 받아들이면 불변식 접두가 `//.claude-` 꼴이 되어, 라우터가
    /// 같은 디렉터리를 두 가지 철자로 보게 된다. 상대 경로 XDG 도 거부한다 — 작업 디렉터리에 따라
    /// 다른 파일을 가리키는 인벤토리는 유일 기록자라는 말을 무의미하게 만든다.
    package static func resolve(home: String?, xdgConfigHome: String?,
                                xdgStateHome: String?) throws(InventoryEnvironmentError) -> InventoryEnvironment {
        guard let home, !home.isEmpty else { throw .homeMissing }
        guard home.hasPrefix("/") else { throw .homeNotAbsolute(home) }
        guard !home.hasSuffix("/") else { throw .homeTrailingSlash(home) }
        let configRoot = try root(xdgConfigHome, name: "XDG_CONFIG_HOME", fallback: home + "/.config")
        let stateRoot = try root(xdgStateHome, name: "XDG_STATE_HOME", fallback: home + "/.local/state")
        let state = URL(fileURLWithPath: stateRoot, isDirectory: true)
        return InventoryEnvironment(
            home: home,
            inventoryFile: URL(fileURLWithPath: configRoot, isDirectory: true)
                .appendingPathComponent("cc-lane", isDirectory: true)
                .appendingPathComponent(inventoryFileName),
            leasesDirectory: state
                .appendingPathComponent("cc-cmds", isDirectory: true)
                .appendingPathComponent("pace", isDirectory: true)
                .appendingPathComponent("leases", isDirectory: true),
            runnerLeasesDirectory: state
                .appendingPathComponent("cc-lane", isDirectory: true)
                .appendingPathComponent("leases", isDirectory: true))
    }

    private static func root(_ value: String?, name: String,
                             fallback: String) throws(InventoryEnvironmentError) -> String {
        guard let value, !value.isEmpty else { return fallback }
        guard value.hasPrefix("/") else { throw .xdgNotAbsolute(name: name, value: value) }
        return value
    }

    /// 모든 `config_dir` 가 시작해야 하는 접두. 라우터의 `${HOME}/.claude-` 와 같은 문자열이다.
    package var configDirPrefix: String { home + "/" + AccountHomeLayout.accountDirectoryPrefix }

    /// 인벤토리 파일이 사는 디렉터리.
    package var inventoryDirectory: URL { inventoryFile.deletingLastPathComponent() }

    /// `…/cc-cmds/pace/holds` — 멈춘 무인 세션의 보호 기록. 임대 표의 형제 디렉터리이고 읽기만 한다.
    ///
    /// 쓰는 쪽도 임대 표 디렉터리의 형제로 정하므로, 상태 루트를 덮어쓴 실행에서도 두 디렉터리는 같은 루트에 있다.
    package var haltHoldsDirectory: URL {
        leasesDirectory.deletingLastPathComponent().appendingPathComponent("holds", isDirectory: true)
    }

    /// `…/cc-cmds/pace/visual-pins` — 살아 있는 런의 시각 발행 고정 기록. 임대 표의 형제 디렉터리이고 읽기만 한다.
    ///
    /// 보호 기록과 같이 쓰는 쪽도 임대 표 디렉터리의 형제로 정한다.
    package var visualPinsDirectory: URL {
        leasesDirectory.deletingLastPathComponent().appendingPathComponent("visual-pins", isDirectory: true)
    }

    /// `…/cc-cmds` — cc-cmds 의 상태 디렉터리. 임대 표 디렉터리의 두 단계 위이고 읽기만 한다.
    ///
    /// 보호 기록·시각 고정 디렉터리와 같이 임대 표 디렉터리에서 정하므로, 상태 루트를 덮어쓴 실행에서도 같은 루트에 있다.
    package var ccCmdsStateDirectory: URL {
        leasesDirectory.deletingLastPathComponent().deletingLastPathComponent()
    }

    var homeURL: URL { URL(fileURLWithPath: home, isDirectory: true) }

    package static let inventoryFileName = "accounts.json"
}

/// 경로 주입의 실패.
package enum InventoryEnvironmentError: Error, Equatable, Sendable {
    case homeMissing
    case homeNotAbsolute(String)
    case homeTrailingSlash(String)
    case xdgNotAbsolute(name: String, value: String)
}
