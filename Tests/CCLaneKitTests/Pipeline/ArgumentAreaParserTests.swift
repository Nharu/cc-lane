import Testing
import Foundation
@testable import CCLaneKit

/// `KERN_PROCARGS2` 파서의 경계·패딩·배치·추출·가리기.
@Suite struct ArgumentAreaParserTests {
    private func parse(_ layout: CensusArgumentBytes) -> ArgumentAreaParse {
        ArgumentAreaParser.parse(layout.area)
    }

    private func parsed(_ layout: CensusArgumentBytes,
                        sourceLocation: SourceLocation = #_sourceLocation) -> ParsedArgumentArea? {
        guard case .parsed(let area) = parse(layout) else {
            Issue.record("파싱 결과가 .parsed 가 아니다", sourceLocation: sourceLocation)
            return nil
        }
        return area
    }

    // MARK: - 경계

    @Test func negativeArgcIsMalformed() {
        #expect(parse(CensusArgumentBytes(argc: -1)) == .malformed)
    }

    @Test func missingExecPathTerminatorIsMalformed() {
        var bytes: [UInt8] = [1, 0, 0, 0]
        bytes += Array("/fixture/claude".utf8)
        #expect(ArgumentAreaParser.parse(ArgumentArea(bytes: bytes)) == .malformed)
        #expect(ArgumentAreaParser.parse(ArgumentArea(bytes: [1, 0])) == .malformed, "argc 네 바이트도 못 채운 영역")
    }

    @Test func argvOverrunIsMalformed() {
        #expect(parse(CensusArgumentBytes(argc: 5, argv: ["claude"], environment: [], apple: [])) == .malformed)
    }

    @Test func nothingAfterArgvIsHidden() {
        #expect(parse(CensusArgumentBytes(argv: ["claude", "sleep"], nulRunLength: 40, environment: [], apple: [])) == .hidden)
        #expect(parse(CensusArgumentBytes(argv: ["claude"], environment: [], apple: [])) == .hidden)
    }

    @Test func unterminatedFinalStringIsMalformed() {
        let layout = CensusArgumentBytes(environment: ["HOME=/Users/me"], unterminatedTail: Array("ptr_munge=".utf8))
        #expect(parse(layout) == .malformed)
    }

    // MARK: - 패딩

    /// `exec_path` 길이를 8 로 나눈 나머지 여덟 가지 모두에서 argv 가 정렬 오프셋에서 시작한다.
    @Test func argvStartsAtAlignedOffsetForEveryPathLengthResidue() {
        for length in 8...15 {
            let execPath = "/" + String(repeating: "a", count: length - 1)
            let layout = CensusArgumentBytes(execPath: execPath, argv: ["claude", "x"],
                                             environment: ["CLAUDE_CONFIG_DIR=/cfg"])
            guard let area = parsed(layout) else { continue }
            #expect(area.execPath == execPath, "길이 \(length)")
            #expect(area.argv == ["claude", "x"], "길이 \(length) 에서 argv 가 밀렸다")
            #expect(area.configDir == .value("/cfg"), "길이 \(length)")
        }
    }

    /// 빈 `argv[0]` 은 정렬 오프셋의 NUL 한 바이트다. 패딩과 함께 통째로 건너뛰면 첫 환경
    /// 문자열이 argv 로 소비되어, 변수가 있는 claude 가 변수 없음으로 읽힌다.
    @Test func emptyArgv0IsCountedNotSkipped() {
        for execPath in ["/a/claude", "/aa/claude", "/fixture/claude/x"] {
            let layout = CensusArgumentBytes(execPath: execPath, argv: [""],
                                             environment: ["CLAUDE_CONFIG_DIR=/cfg", "HOME=/Users/me"])
            guard let area = parsed(layout) else { continue }
            #expect(area.argv == [""])
            #expect(area.configDir == .value("/cfg"), "\(execPath): 첫 환경 문자열이 argv 로 소비됐다")
            #expect(area.home == .value("/Users/me"))
        }
    }

    @Test func nonNulPaddingIsMalformed() {
        // "/a/claude" 는 종결 NUL 을 합쳐 10 바이트라 패딩이 6 바이트다.
        let layout = CensusArgumentBytes(execPath: "/a/claude", padding: [0, 0, 0x41, 0, 0, 0],
                                         environment: ["HOME=/Users/me"])
        #expect(parse(layout) == .malformed)
    }

    @Test func alignedOffsetPastBufferEndIsMalformed() {
        let layout = CensusArgumentBytes(argc: 0, execPath: "/a/claude", padding: [0, 0], argv: [],
                                         environment: [], apple: [])
        #expect(parse(layout) == .malformed)
    }

    // MARK: - 배치

    /// 제목 재작성은 argv 저장 공간을 제목으로 덮고 나머지를 0 으로 지운다. 그 뒤의 긴 NUL
    /// 연속을 통째로 건너뛰어야 환경이 보인다.
    @Test func titleRewrittenArgvKeepsEnvironment() {
        let layout = CensusArgumentBytes(argv: ["claude", "", ""], nulRunLength: 106,
                                         environment: ["CLAUDE_CONFIG_DIR=/cfg"])
        guard let area = parsed(layout) else { return }
        #expect(area.argv == ["claude", "", ""])
        #expect(area.configDir == .value("/cfg"))
    }

    @Test func emptyEnvironmentReadsNoKeysFromApple() {
        let layout = CensusArgumentBytes(argv: ["claude", "sleep", "30"], nulRunLength: 102, environment: [],
                                         apple: ["executable_path=/fixture/claude", "ptr_munge=", "main_stack=",
                                                 "executable_file=0x1a01000009,0x2b3c", "dyld_file=0x1a01000009,0x1f",
                                                 "executable_cdhash=00", "th_port="])
        guard let area = parsed(layout) else { return }
        #expect(area.configDir == .absent)
        #expect(area.home == .absent)
    }

    @Test func appleEndingAtBufferEndIsAbsentNotMalformed() {
        let layout = CensusArgumentBytes(environment: [], apple: ["executable_path=/fixture/claude"])
        #expect(layout.bytes.last == 0, "배치가 NUL 로 정확히 끝나야 하는 표본이다")
        guard let area = parsed(layout) else { return }
        #expect(area.configDir == .absent)
    }

    @Test func zeroedAppleEntriesAreSkipped() {
        let layout = CensusArgumentBytes(environment: ["HOME=/Users/me"],
                                         apple: ["executable_path=/fixture/claude", "", "", "ptr_munge=", ""])
        guard let area = parsed(layout) else { return }
        #expect(area.home == .value("/Users/me"))
    }

    // MARK: - 추출

    @Test func valuesAreVerbatim() {
        let layout = CensusArgumentBytes(environment: ["CLAUDE_CONFIG_DIR=/Users/me/cfg//a/", "HOME=rel/home"])
        guard let area = parsed(layout) else { return }
        #expect(area.configDir == .value("/Users/me/cfg//a/"))
        #expect(area.home == .value("rel/home"))
    }

    @Test func equalDuplicatesCollapse() {
        let layout = CensusArgumentBytes(environment: ["CLAUDE_CONFIG_DIR=/cfg", "PATH=/bin", "CLAUDE_CONFIG_DIR=/cfg"])
        #expect(parsed(layout)?.configDir == .value("/cfg"))
    }

    @Test func differingDuplicatesConflict() {
        let layout = CensusArgumentBytes(environment: ["HOME=/Users/a", "HOME=/Users/b"])
        #expect(parsed(layout)?.home == .conflicting)
    }

    @Test func nonUTF8ValueIsUndecodable() {
        let layout = CensusArgumentBytes(rawEnvironment: [Array("CLAUDE_CONFIG_DIR=/cfg".utf8) + [0xFF, 0xFE]])
        #expect(parsed(layout)?.configDir == .undecodable)
    }

    @Test func onlyExactPrefixesMatch() {
        let layout = CensusArgumentBytes(environment: ["XCLAUDE_CONFIG_DIR=/x", "CLAUDE_CONFIG_DIRX=/y",
                                                       "HOMEX=/z", "XHOME=/w", "home=/v"])
        guard let area = parsed(layout) else { return }
        #expect(area.configDir == .absent)
        #expect(area.home == .absent)
    }

    @Test func appleKeysAreNeverExtracted() {
        let layout = CensusArgumentBytes(environment: ["PATH=/bin"],
                                         apple: ["executable_path=/Users/me/.claude", "ptr_munge=", "main_stack=",
                                                 "executable_file=0x1,0x2", "dyld_file=0x1,0x2", "executable_cdhash=00",
                                                 "executable_boothash=00", "arm64e_abi=os", "th_port="])
        guard let area = parsed(layout) else { return }
        #expect(area.configDir == .absent)
        #expect(area.home == .absent)
    }

    @Test func execPathIsExposedVerbatim() {
        for execPath in ["/Users/me/.local/bin/claude", "bin/claude", ""] {
            #expect(parsed(CensusArgumentBytes(execPath: execPath))?.execPath == execPath)
        }
    }

    // MARK: - 가리기

    private static let secretMarker = "cc-lane-secret-marker"

    private func renderings(of value: Any) -> [String] {
        var dumped = ""
        dump(value, to: &dumped)
        return [String(describing: value), String(reflecting: value), "\(value)", dumped]
    }

    @Test func argumentAreaRedactsInEveryRendering() {
        let area = CensusArgumentBytes(environment: ["CLAUDE_CONFIG_DIR=/\(Self.secretMarker)"]).area
        for rendering in renderings(of: area) {
            #expect(!rendering.contains(Self.secretMarker), "인자 영역이 렌더링에 샜다")
            #expect(rendering.contains("\(area.bytes.count) bytes"))
        }
        #expect(Mirror(reflecting: area).children.isEmpty)
    }

    @Test func parsedArgumentAreaRedactsInEveryRendering() {
        let layout = CensusArgumentBytes(execPath: "/\(Self.secretMarker)/claude", argv: ["claude", Self.secretMarker],
                                         environment: ["CLAUDE_CONFIG_DIR=/\(Self.secretMarker)"])
        guard let area = parsed(layout) else { return }
        for rendering in renderings(of: area) {
            #expect(!rendering.contains(Self.secretMarker), "파싱한 인자 영역이 렌더링에 샜다")
            #expect(rendering.contains("\(layout.bytes.count) bytes"))
        }
        #expect(Mirror(reflecting: area).children.isEmpty)
    }
}
