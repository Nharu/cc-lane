/// 실행 이미지의 분류.
enum ClaudeImageClass: Sendable, Equatable {
    /// 네이티브 설치: 마지막 세 구성 요소가 `claude`, `versions`, ASCII 숫자로 시작하는 이름.
    case nativeVersioned
    /// basename 이 바이트 그대로 `claude`.
    case namedClaude
    /// basename 이 `node`. claude 인지는 argv 로 가른다.
    case node
    case other
}

/// claude CLI 프로세스의 정체 판정. 주입 가능한 술어가 아니라 고정된 합집합이다 — 잘못 설정된
/// 술어는 아무것도 세지 않는 조용한 통과가 된다.
///
/// 정체는 해석된 이미지(커널의 `p_comm` 과 이미지 경로)로 정한다. argv0 은 node 이미지에만 쓴다 —
/// `exec -a claude` 로 띄운 셸은 claude 가 아니다.
enum ClaudeIdentity {
    /// npm 설치 claude 의 진입 스크립트가 끝나는 모양.
    static let cliScriptSuffix = "/@anthropic-ai/claude-code/cli.js"

    /// 판독 없이 거르는 사전 검사. 커널은 `p_comm` 을 해석된 이미지 이름에서 정하고 제목 재작성도
    /// 그것을 바꾸지 않으므로, 네이티브 설치(버전 이름, 숫자로 시작)·`claude`·`node` 가 아닌
    /// 항목은 claude 일 수 없다.
    static func isCandidate(imageName: String) -> Bool {
        if bytesEqual(imageName, "claude") || bytesEqual(imageName, "node") { return true }
        guard let first = imageName.utf8.first else { return false }
        return isASCIIDigit(first)
    }

    static func imageClass(_ imagePath: String) -> ClaudeImageClass {
        let components = imagePath.split(separator: "/")
        let count = components.count
        if count >= 3,
           bytesEqual(components[count - 3], "claude"),
           bytesEqual(components[count - 2], "versions"),
           let first = components[count - 1].utf8.first,
           isASCIIDigit(first) {
            return .nativeVersioned
        }
        guard let basename = components.last else { return .other }
        if bytesEqual(basename, "claude") { return .namedClaude }
        if bytesEqual(basename, "node") { return .node }
        return .other
    }

    /// node 이미지가 claude 를 돌리는가.
    ///
    /// (i) `argv[1...]` 중 하나가 진입 스크립트 모양으로 끝나거나, 절대 경로이고 그 정규 경로가
    /// 그렇게 끝난다. 심볼릭 링크로 띄운 npm claude 는 argv 에 링크 철자를 남기기 때문이다. 상대
    /// 요소는 풀지 않는다 — 센서스가 모르는 대상의 작업 디렉터리 기준이다.
    /// (ii) `argv[0]` 이 `claude` 이거나 `claude ` 로 시작한다. CLI 가 제목을 설정하면 argv 저장
    /// 공간이 제목으로 덮이고 나머지가 0 으로 지워져 (i) 의 요소가 사라진다.
    static func nodeRunsClaude(argv: [String], resolver: any PathResolving) -> Bool {
        if let title = argv.first,
           bytesEqual(title, "claude") || title.utf8.starts(with: "claude ".utf8) {
            return true
        }
        for argument in argv.dropFirst() {
            if bytesHaveSuffix(argument, cliScriptSuffix) { return true }
            guard argument.utf8.first == UInt8(ascii: "/") else { continue }
            switch resolver.resolve(argument) {
            case .resolved(let real):
                if bytesHaveSuffix(real, cliScriptSuffix) { return true }
            case .nonexistent, .failed:
                continue
            }
        }
        return false
    }

    /// 바이트 비교. `String` 의 `==` 는 유니코드 정준 동치로 비교하므로 쓰지 않는다.
    private static func bytesEqual<S: StringProtocol>(_ lhs: S, _ rhs: String) -> Bool {
        lhs.utf8.elementsEqual(rhs.utf8)
    }

    private static func bytesHaveSuffix(_ string: String, _ suffix: String) -> Bool {
        string.utf8.reversed().starts(with: suffix.utf8.reversed())
    }

    private static func isASCIIDigit(_ byte: UInt8) -> Bool {
        byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9")
    }
}
