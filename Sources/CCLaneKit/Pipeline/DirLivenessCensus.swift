import Darwin

/// 설정 디렉터리마다 그것을 쓰는 살아 있는 claude CLI 프로세스를 하위 프로세스 없이 센다.
///
/// 호출할 때만 프로세스 표를 정확히 한 번 읽는다. 상주 폴링도 캐시도 없다. 그 한 번은 시점의
/// 사진이라, 스냅숏 뒤에 시작하거나 claude 로 exec 한 프로세스는 그 호출에서 보이지 않는다 — 그
/// 창은 소비자의 잠금이 닫는다.
///
/// 판정을 읽는 쪽은 `isProvenIdle` 만 허락으로 읽는다(`DirLiveness`).
struct DirLivenessCensus: Sendable {
    private let accountHome: String
    private let invokingUID: uid_t
    private let source: any ProcessTableSource
    private let resolver: any PathResolving

    /// 운영 초기화.
    ///
    /// `accountHome` 은 호출 uid 에 대해 사용자 데이터베이스에 기록된 절대 홈 디렉터리 — `HOME` 이
    /// 없거나 비었을 때 CLI 런타임이 쓰는 것 — 이며 호출자의 `$HOME` 이 아니다. 덮어쓴 `HOME` 으로
    /// 도는 호출자가 자기 값을 넘기면 `HOME` 없는 대상이 가짜 홈에 귀속되고, 그 CLI 가 실제로 쓰는
    /// 디렉터리가 거짓 `.idle` 로 읽힌다. 이 타깃은 그 값을 스스로 조회하지 않으므로 실행 조립
    /// 지점이 얻어 넘긴다.
    init(accountHome: String) {
        self.init(accountHome: accountHome,
                  invokingUID: DarwinProcessTable.invokingUID(),
                  source: DarwinProcessTable(),
                  resolver: RealpathResolver())
    }

    /// 픽스처 초기화.
    init(accountHome: String, invokingUID: uid_t,
         source: any ProcessTableSource, resolver: any PathResolving) {
        self.accountHome = accountHome
        self.invokingUID = invokingUID
        self.source = source
        self.resolver = resolver
    }

    /// 입력 하나당 판정 하나를 입력 순서대로 돌려준다. 빈 입력도 표를 한 번 읽는다.
    ///
    /// **던지지 않는다.** 프로세스별 실패는 `UndeterminedCause` 라는 데이터이고, 표 실패는 모든
    /// 질의가 `.processTableUnreadable` 을 지닌 `.undeterminable` 이 되는 것이다. 던지는 모양에서는
    /// 소비자 쪽 `try?` 접기 한 번이 판정 0 개를 내고 아무것도 거부하지 않는다.
    func liveness(of configDirs: [String]) -> [DirLiveness] {
        let census = takeCensus()
        return configDirs.map { verdict(for: $0, census: census) }
    }

    // MARK: - 센서스

    private enum Census {
        case tableUnreadable(errno: Int32)
        case read(Tally)
    }

    /// 한 호출 안에서만 쓰이는 묶음. 밖으로 드러나지 않는다.
    private struct Tally {
        var groups: [String: [ConfigDirSpelling: [pid_t]]] = [:]
        var unresolved: [String: [ConfigDirSpelling: [pid_t]]] = [:]
        var undetermined: [UndeterminedProcess] = []
    }

    /// 프로세스 하나를 분류한 결과.
    private enum Finding {
        case notCounted
        case undetermined(UndeterminedCause)
        case claude(ParsedArgumentArea)
    }

    /// 귀속 결과.
    private enum Attribution {
        case grouped(key: String, spelling: ConfigDirSpelling)
        case unresolved(key: String, spelling: ConfigDirSpelling)
        case undetermined(UndeterminedCause)
    }

    private func takeCensus() -> Census {
        let entries: [ProcessTableEntry]
        switch source.snapshot() {
        case .entries(let read):
            entries = read
        case .failed(let code):
            return .tableUnreadable(errno: code)
        }

        var tally = Tally()
        var seen: Set<pid_t> = []
        // pid 오름차순으로 돌면 묶음의 pid 배열과 판정불가 목록이 저절로 오름차순이 되고, 스냅숏
        // 순서가 판정에 닿지 않는다.
        for entry in entries.sorted(by: { $0.pid < $1.pid }) where seen.insert(entry.pid).inserted {
            guard ClaudeIdentity.isCandidate(imageName: entry.imageName), !entry.isZombie else { continue }
            let finding = entry.uid == invokingUID ? classifySameUser(entry) : classifyOtherUser(entry)
            switch finding {
            case .notCounted:
                continue
            case .undetermined(let cause):
                tally.undetermined.append(UndeterminedProcess(pid: entry.pid, imageName: entry.imageName, cause: cause))
            case .claude(let area):
                switch attribute(area) {
                case .grouped(let key, let spelling):
                    tally.groups[key, default: [:]][spelling, default: []].append(entry.pid)
                case .unresolved(let key, let spelling):
                    tally.unresolved[key, default: [:]][spelling, default: []].append(entry.pid)
                case .undetermined(let cause):
                    tally.undetermined.append(UndeterminedProcess(pid: entry.pid, imageName: entry.imageName, cause: cause))
                }
            }
        }
        return .read(tally)
    }

    /// 다른 사용자: 이미지 경로만 읽고 재확인하지 않는다. 재확인이 고를 수 있는 어떤 결과도
    /// 판정을 바꾸지 않는다 — 읽는 사이 종료와 권한 거부는 둘 다 센서스 전체 판정불가이고, 재사용된
    /// pid 가 claude 아닌 이미지를 보이면 원래 프로세스는 이미 끝났다.
    private func classifyOtherUser(_ entry: ProcessTableEntry) -> Finding {
        switch source.imagePath(entry.pid) {
        case .failed(let code):
            return .undetermined(.identityUnreadable(errno: code))
        case .path(let path):
            switch ClaudeIdentity.imageClass(path) {
            case .nativeVersioned, .namedClaude:
                return .undetermined(.environmentDenied(uid: entry.uid))
            case .node:
                return .undetermined(.argumentsDenied(uid: entry.uid))
            case .other:
                return .notCounted
            }
        }
    }

    /// 같은 사용자: 이미지 경로, 인자 영역, 정체 판정, 재확인 순.
    private func classifySameUser(_ entry: ProcessTableEntry) -> Finding {
        let knownClass: ClaudeImageClass?
        let imageErrno: Int32
        switch source.imagePath(entry.pid) {
        case .path(let path):
            let imageClass = ClaudeIdentity.imageClass(path)
            switch imageClass {
            case .other:
                return .notCounted
            case .nativeVersioned, .namedClaude, .node:
                knownClass = imageClass
                imageErrno = 0
            }
        case .failed(let code):
            knownClass = nil
            imageErrno = code
        }

        let parse: ArgumentAreaParse
        switch source.argumentArea(entry.pid) {
        case .failed(let code):
            // 정체 원천을 하나도 못 읽었으면 이미지 경로의 errno 가, 이미지를 알면 인자 영역의
            // errno 가 원인이다. 어느 쪽이든 재확인이 읽는 사이 종료와 가른다.
            let cause: UndeterminedCause = knownClass == nil
                ? .identityUnreadable(errno: imageErrno)
                : .argumentAreaUnreadable(errno: code)
            return recheck(entry, keeping: .undetermined(cause))
        case .bytes(let area):
            parse = ArgumentAreaParser.parse(area)
        }

        let area: ParsedArgumentArea
        switch parse {
        case .parsed(let parsed):
            area = parsed
        case .hidden:
            let cause: UndeterminedCause = knownClass == nil ? .identityUnreadable(errno: imageErrno) : .environmentHidden
            return recheck(entry, keeping: .undetermined(cause))
        case .malformed:
            let cause: UndeterminedCause = knownClass == nil ? .identityUnreadable(errno: imageErrno) : .argumentAreaMalformed
            return recheck(entry, keeping: .undetermined(cause))
        }

        let imageClass: ClaudeImageClass
        if let knownClass {
            imageClass = knownClass
        } else {
            // 이미지 경로를 못 읽었을 때만 exec_path 로 대신한다. 커널은 exec 에 넘겨진 문자열을
            // 그대로 기록하므로 상대 exec_path 가 실제로 생기며, 그것은 센서스가 모르는 대상의
            // 작업 디렉터리 기준이라 풀지 않는다. 절대 경로라도 풀리지 않으면 정체를 정할 수 없다.
            guard area.execPath.utf8.first == UInt8(ascii: "/") else {
                return recheck(entry, keeping: .undetermined(.identityUnreadable(errno: imageErrno)))
            }
            switch resolver.resolve(area.execPath) {
            case .resolved(let real):
                imageClass = ClaudeIdentity.imageClass(real)
            case .nonexistent, .failed:
                return recheck(entry, keeping: .undetermined(.identityUnreadable(errno: imageErrno)))
            }
        }

        switch imageClass {
        case .other:
            return .notCounted
        case .node:
            guard ClaudeIdentity.nodeRunsClaude(argv: area.argv, resolver: resolver) else { return .notCounted }
        case .nativeVersioned, .namedClaude:
            break
        }
        return recheck(entry, keeping: .claude(area))
    }

    /// 판독을 쓰는 같은 사용자 후보의 재확인. 시작 시각과 `p_comm` 을 함께 비교해 pid 재사용과
    /// 판독 사이의 exec 를 잡는다 — 한 이미지의 정체가 다른 이미지의 환경과 짝지어지지 않는다.
    private func recheck(_ entry: ProcessTableEntry, keeping finding: Finding) -> Finding {
        switch source.kernelEntry(entry.pid) {
        case .failed(let code):
            return .undetermined(.kernelEntryUnreadable(errno: code))
        case .absent, .zombie:
            return .undetermined(.exitedDuringRead)
        case .alive(let imageName, let start):
            guard imageName.utf8.elementsEqual(entry.imageName.utf8), start == entry.start else {
                return .undetermined(.exitedDuringRead)
            }
            return finding
        }
    }

    // MARK: - 귀속

    private func attribute(_ area: ParsedArgumentArea) -> Attribution {
        switch area.configDir {
        case .value(let raw):
            guard Self.isAbsolute(raw) else { return .undetermined(.relativeConfigDir) }
            return bind(raw, spelling: .explicit(raw))
        case .conflicting:
            return .undetermined(.conflictingDuplicate)
        case .undecodable:
            return .undetermined(.undecodableValue)
        case .absent:
            return attributeToDefault(home: area.home)
        }
    }

    /// 기본 디렉터리는 대상 프로세스 자신의 `HOME` 에서 정한다. `HOME` 이 없거나 비면 CLI
    /// 런타임처럼 계정 홈으로 떨어진다. 호출자 쪽 값은 쓰지 않는다.
    private func attributeToDefault(home: ExtractedValue) -> Attribution {
        let base: String
        switch home {
        case .value(let value):
            base = value.isEmpty ? accountHome : value
        case .absent:
            base = accountHome
        case .conflicting:
            return .undetermined(.conflictingDuplicate)
        case .undecodable:
            return .undetermined(.undecodableValue)
        }
        guard Self.isAbsolute(base) else { return .undetermined(.relativeConfigDir) }
        return bind(base + "/.claude", spelling: .defaulted)
    }

    private func bind(_ path: String, spelling: ConfigDirSpelling) -> Attribution {
        switch resolver.resolve(path) {
        case .resolved(let real):
            return .grouped(key: real, spelling: spelling)
        case .nonexistent:
            return .unresolved(key: Self.lexical(path), spelling: spelling)
        case .failed(let code):
            return .undetermined(.resolutionFailed(errno: code))
        }
    }

    // MARK: - 판정

    private func verdict(for query: String, census: Census) -> DirLiveness {
        let queryReason: UndeterminedReason?
        let resolvedPath: String?
        if !Self.isAbsolute(query) {
            queryReason = .queryNotAbsolute
            resolvedPath = nil
        } else {
            switch resolver.resolve(query) {
            case .resolved(let real):
                queryReason = nil
                resolvedPath = real
            case .nonexistent:
                queryReason = .queryNonexistent
                resolvedPath = nil
            case .failed(let code):
                queryReason = .queryUnresolvable(errno: code)
                resolvedPath = nil
            }
        }

        let tally: Tally
        switch census {
        case .tableUnreadable(let code):
            return .undeterminable(resolvedPath: resolvedPath, counted: .empty,
                                   causes: (queryReason.map { [$0] } ?? []) + [.processTableUnreadable(errno: code)])
        case .read(let read):
            tally = read
        }

        let processCauses = tally.undetermined.map { UndeterminedReason.process($0) }
        if let queryReason {
            return .undeterminable(resolvedPath: nil,
                                   counted: DirUsage(bySpelling: tally.unresolved[Self.lexical(query)] ?? [:]),
                                   causes: [queryReason] + processCauses)
        }
        guard let resolvedPath else {
            // 질의 사유가 없으면 정규 경로가 있다. 이 분기는 그 불변식이 깨졌을 때도 판정을
            // 유휴로 두지 않기 위한 것이다.
            return .undeterminable(resolvedPath: nil, counted: .empty, causes: [.queryNonexistent] + processCauses)
        }
        let counted = DirUsage(bySpelling: tally.groups[resolvedPath] ?? [:])
        if !processCauses.isEmpty {
            return .undeterminable(resolvedPath: resolvedPath, counted: counted, causes: processCauses)
        }
        if counted.count == 0 {
            return .idle(resolvedPath: resolvedPath)
        }
        return .live(resolvedPath: resolvedPath, counted: counted)
    }

    // MARK: - 경로

    private static func isAbsolute(_ path: String) -> Bool {
        path.utf8.first == UInt8(ascii: "/")
    }

    /// 정규화하지 못한 경로의 묶기 열쇠. `//` 를 줄이고 `.` 과 후행 `/` 를 떼며 `..` 은 남긴다 —
    /// `..` 을 접으면 심볼릭 링크를 지나는 경로를 다른 디렉터리로 옮긴다.
    static func lexical(_ path: String) -> String {
        let components = path.split(separator: "/").filter { !$0.utf8.elementsEqual(".".utf8) }
        let joined = components.joined(separator: "/")
        if isAbsolute(path) { return "/" + joined }
        return joined.isEmpty ? "." : joined
    }
}
