import Foundation

/// 계정 디렉터리 하나의 로그인 상태. 사용량 파일의 `login` 값이다.
enum AccountLogin: String, Sendable {
    /// `.claude.json` 이 조직 uuid 를 싣고 있다.
    case ok
    /// `.claude.json` 은 읽히는데 로그인한 계정이 없다.
    case loggedOut = "logged-out"
    /// `.claude.json` 이 없거나 읽을 수 없거나 JSON 이 아니다. 로그인 여부를 모른다.
    case unknown
}

/// 계정 디렉터리 하나의 신원 — 로그인 상태와 조직 해시.
///
/// `<config_dir>/.claude.json` 의 `oauthAccount.organizationUuid` 하나만 읽고 곧바로 ``OrgHash`` 로
/// 바꾼다. 원문 uuid 는 이 타입의 어떤 필드에도 남지 않는다. 그 파일의 다른 필드는 읽지 않는다.
///
/// `config_dir` 는 인벤토리의 **축자 문자열**에 파일 이름을 이어 붙이기만 한다. 끝 슬래시 하나가
/// 키체인 슬롯을 바꾸는 값이라, 여기서 표준화하면 판독 대상과 CLI 가 보는 디렉터리가 어긋날 수 있다.
/// 판독은 읽기 전용이다.
struct AccountIdentity: Equatable, Sendable {
    let login: AccountLogin
    /// 로그인 상태가 `ok` 일 때만 있다.
    let orgHash: OrgHash?

    static let fileName = ".claude.json"

    /// 계정 디렉터리의 `.claude.json` 경로. 축자 결합이다.
    static func file(configDir: String) -> URL {
        URL(fileURLWithPath: configDir + "/" + fileName, isDirectory: false)
    }

    static func read(configDir: String) -> AccountIdentity {
        let data: Data
        do {
            guard let read = try StoreIO.readData(at: file(configDir: configDir)) else {
                return AccountIdentity(login: .unknown, orgHash: nil)
            }
            data = read
        } catch {
            return AccountIdentity(login: .unknown, orgHash: nil)
        }
        return decode(data)
    }

    /// 바이트에서 신원으로. I/O 가 없어 픽스처로 그대로 시험된다.
    static func decode(_ data: Data) -> AccountIdentity {
        guard case .object(let root) = (try? CanonJSON.parse(data)) else {
            return AccountIdentity(login: .unknown, orgHash: nil)
        }
        guard case .present(.object(let account)) = root.get("oauthAccount"),
              case .present(.string(let uuid)) = account.get("organizationUuid"),
              !uuid.value.isEmpty
        else {
            return AccountIdentity(login: .loggedOut, orgHash: nil)
        }
        return AccountIdentity(login: .ok, orgHash: OrgHash(organizationUUID: uuid.value))
    }
}
