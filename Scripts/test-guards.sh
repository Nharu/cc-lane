#!/bin/bash
# EngineGuards 스캐너 자가검증 — 별도 throwaway 픽스처에 위반을 심어 스캐너의
# 종료 코드와 진단(file:line:col)을 단언한다.
#
# 실제 엔진 소스에 위반을 상주시키면 가드가 자기 자신의 빌드를 막아 순환이 생기므로,
# 픽스처는 반드시 격리된 임시 디렉토리에 만들고 끝나면 정리한다. 스캐너는 프리빌드
# 페이로드 그 자체(/bin/bash scan-engine-guards.sh <files>)이므로, 스캐너를 직접
# 호출하는 것이 플러그인이 빌드 시 실행하는 경로와 동일하다. 스캐너는 구성상 read-only이며
# 샌드박스가 감싸지 않으므로 신뢰 코드로 리뷰한다.
#
# 스캐너 종료 코드: 0=clean(>=1 파일) / 1=금지 패턴 또는 오작동 / 2=빈 argv(배선 실패).
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
SCANNER="$HERE/../Plugins/EngineGuards/scan-engine-guards.sh"

FIX="$(mktemp -d "${TMPDIR:-/tmp}/cc-test-guards.XXXXXX")"
trap 'rm -rf "$FIX"' EXIT
OUTF="$FIX/.stdout"      # 스캐너 stdout 분리 캡처용
ERRF="$FIX/.stderr"      # 스캐너 stderr(진단) 분리 캡처용

PASS=0
TOTAL_FAILS=0

# mkfile <상대경로> <내용> — 픽스처 파일을 만들고 절대경로를 stdout으로 반환.
mkfile() {
    local f="$FIX/$1"
    mkdir -p "$(dirname "$f")"
    printf '%s\n' "$2" > "$f"
    printf '%s' "$f"
}

# _record <레이블> <ok(0|1)> <rc> <err> — 결과 집계 + 실패 리포트.
_record() {
    local label="$1" ok="$2" rc="$3" err="$4"
    if [ "$ok" -eq 1 ]; then
        PASS=$((PASS + 1))
    else
        TOTAL_FAILS=$((TOTAL_FAILS + 1))
        echo "FAIL: $label (rc=$rc)" >&2
        [ -n "$err" ] && echo "      stderr: $err" >&2
    fi
}

# 스캐너 stdout/stderr를 분리 캡처한다. 진단은 stderr로만 나가고 stdout은 항상
# 비어 있어야 하므로(read-only 계약), 모든 check는 stdout 비어있음을 함께 가드한다.
# 파이프를 쓰지 않아 rc는 스캐너의 종료 코드다($? 규율, $PIPESTATUS 불필요).
_run() {
    bash "$SCANNER" "$@" >"$OUTF" 2>"$ERRF"
}

# check <레이블> <기대 종료코드> <칸요구: yes|no> -- <스캐너 인자...>
check() {
    local label="$1" exp_rc="$2" want_col="$3"; shift 3
    [ "${1:-}" = "--" ] && shift
    local rc ok=1 out err
    _run "$@"; rc=$?
    out="$(cat "$OUTF")"; err="$(cat "$ERRF")"
    [ "$rc" -ne "$exp_rc" ] && ok=0
    [ -n "$out" ] && ok=0                       # stdout 계약: 항상 비어 있어야 함
    if [ "$want_col" = "yes" ] && ! printf '%s' "$err" | grep -qE ':[0-9]+:[0-9]+: error:'; then
        ok=0
    fi
    _record "$label" "$ok" "$rc" "$err"
}

# check_err <레이블> <기대 종료코드> <stderr 부분문자열> -- <스캐너 인자...>
# rc 일치 + stdout 비어있음 + stderr가 정확한 부분문자열을 포함하는지 단언.
# 칸/줄 완전일치(RSTART·FNR·FILENAME 회귀 검출)에 쓴다.
check_err() {
    local label="$1" exp_rc="$2" needle="$3"; shift 3
    [ "${1:-}" = "--" ] && shift
    local rc ok=1 out err
    _run "$@"; rc=$?
    out="$(cat "$OUTF")"; err="$(cat "$ERRF")"
    [ "$rc" -ne "$exp_rc" ] && ok=0
    [ -n "$out" ] && ok=0
    case "$err" in *"$needle"*) : ;; *) ok=0 ;; esac
    _record "$label" "$ok" "$rc" "$err"
}

# ── 엔진 모드 (플래그 없음; 6패턴 전부 + carve-out) ──────────────────────────
CLEAN=$(mkfile "Clean.swift" 'let answer = 42')
check "engine/clean"                    0 no  -- "$CLEAN"

# 패턴 1 계열 (홈-디렉토리 API — 열거형 + 열거형 FileManager arm)
P1=$(mkfile "P1.swift" 'func b() -> String { NSHomeDirectory() }')
check "engine/pattern1 NSHomeDirectory" 1 yes -- "$P1"

# 칸 완전일치: `let h = NSHomeDirectory()`의 NSHomeDirectory는 1행 9칸 (RSTART 정확성)
P1COL=$(mkfile "P1col.swift" 'let h = NSHomeDirectory()')
check_err "engine/pattern1 exact col :1:9:" 1 "$P1COL:1:9: error:" -- "$P1COL"

P1FM=$(mkfile "P1fm.swift" 'let u = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)')
check "engine/pattern1 FM urls appSupport" 1 yes -- "$P1FM"

P1FM1=$(mkfile "P1fm1.swift" 'let u = FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)')
check "engine/pattern1 FM url singular" 1 yes -- "$P1FM1"

P1NSP=$(mkfile "P1nsp.swift" 'let p = NSSearchPathForDirectoriesInDomains(.applicationSupportDirectory, .userDomainMask, true)')
check "engine/pattern1 NSSearchPath"    1 yes -- "$P1NSP"

P1PW=$(mkfile "P1pw.swift" 'let p = getpwuid(0)')
check "engine/pattern1 getpwuid"        1 yes -- "$P1PW"

P1URL=$(mkfile "P1url.swift" 'let u = URL.applicationSupportDirectory')
check "engine/pattern1 URL.applicationSupportDirectory" 1 yes -- "$P1URL"

# 자격증명-무관 접근자는 오탐하지 않음 (광역 \.[a-zA-Z]+Directory 배제)
P1CACHE=$(mkfile "P1cache.swift" 'let u = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)')
check "engine/pattern1 FM caches (no false positive)" 0 no -- "$P1CACHE"

# 패턴 2 (keychain)
P2=$(mkfile "P2.swift" 'let a = kSecUseDataProtectionKeychain')
check "engine/pattern2 keychain"        1 yes -- "$P2"

# 패턴 3 (backups/ 경계형)
P3=$(mkfile "P3.swift" 'let p = "backups/last"')
check "engine/pattern3 backups slash"   1 yes -- "$P3"

# 경계형이라 다른 단어 접미사 backups는 오탐하지 않음
P3OLD=$(mkfile "P3old.swift" 'let p = "oldbackups/x"')
check "engine/pattern3 oldbackups (no false positive)" 0 no -- "$P3OLD"

# 패턴 4 (비허용 파일의 ccSwapGeneration)
P4=$(mkfile "Other/Elsewhere.swift" 'let x = doc["ccSwapGeneration"]')
check "engine/pattern4 ccSwapGeneration" 1 yes -- "$P4"

# 패턴 5 (UI import — 키워드형 + 후행경계)
P5=$(mkfile "P5.swift" 'import AppKit')
check "engine/pattern5 plain import"    1 yes -- "$P5"

P5C=$(mkfile "P5c.swift" 'import class AppKit.NSWindow')
check "engine/pattern5 import class submodule" 1 yes -- "$P5C"

P5S=$(mkfile "P5s.swift" 'import struct SwiftUI.Color')
check "engine/pattern5 import struct submodule" 1 yes -- "$P5S"

# 후행경계라 AppKitchen 등 접두 우연 일치는 오탐하지 않음
P5X=$(mkfile "P5x.swift" 'import AppKitchen')
check "engine/pattern5 AppKitchen (no false positive)" 0 no -- "$P5X"

# carve-out: 정본 경로의 ccSwapGeneration 리터럴은 면제(위치 전용, 전체 경로 세그먼트 앵커)
ALLOW_OK=$(mkfile "Sources/CCLaneKit/Generation/LegacyGenerationProbe.swift" 'let g = doc["ccSwapGeneration"] as? Int ?? 0')
check "engine/carve-out allowed literal" 0 no  -- "$ALLOW_OK"

# 정본 파일이라도 다른 금지 패턴(홈 디렉토리 API)은 여전히 잡힘
ALLOW_OTHER=$(mkfile "Sources/CCLaneKit/Generation/LegacyGenerationProbe.swift" 'func h() -> String { NSHomeDirectory() }')
check "engine/allowed file other pattern" 1 yes -- "$ALLOW_OTHER"

# 중첩 동명 impostor는 정본이 아니므로 면제되지 않고 패턴 4 검출
IMPOSTOR=$(mkfile "Sources/CCLaneKit/Sub/Generation/LegacyGenerationProbe.swift" 'let x = doc["ccSwapGeneration"]')
check "engine/carve-out nested impostor detected" 1 yes -- "$IMPOSTOR"

# 엔진 자기 키 ccSwapLaneGeneration 은 패턴 4에 오발하지 않음
SELFKEY=$(mkfile "SelfKey.swift" 'let ccSwapLaneGeneration = 5')
check "engine/self key ccSwapLaneGeneration" 0 no -- "$SELFKEY"

# 한 호출에 다파일 전달 — FNR/FILENAME 파일별 리셋(둘째 파일 2행 위반이 :2:로 명명되는지)
MA=$(mkfile "MultiA.swift" "$(printf 'let a = 1\nlet b = 2')")
MB=$(mkfile "MultiB.swift" "$(printf 'let ok = 1\nlet h = NSHomeDirectory()')")
check_err "engine/multi-file FNR reset" 1 "$MB:2:9: error:" -- "$MA" "$MB"

# 패턴 6 (엔진이 프로세스 환경으로 자기 루트를 해석하는 것 — 엔진 전용)
P6=$(mkfile "P6.swift" 'let e = ProcessInfo.processInfo.environment["HOME"]')
check "engine/pattern6 ProcessInfo.environment" 1 yes -- "$P6"

# 축약 형태(중간 processInfo 없음)도 잡힌다
P6B=$(mkfile "P6b.swift" 'let e = ProcessInfo.environment')
check "engine/pattern6 bare ProcessInfo.environment" 1 yes -- "$P6B"

# 칸 완전일치: `let e = ProcessInfo...`의 ProcessInfo는 1행 9칸 (RSTART 정확성)
P6COL=$(mkfile "P6col.swift" 'let e = ProcessInfo.processInfo.environment["HOME"]')
check_err "engine/pattern6 exact col :1:9:" 1 "$P6COL:1:9: error:" -- "$P6COL"

# ProcessInfo 없는 environment 접근자는 오탐하지 않음 — environ 뒤가 식별자 문자라 걸러진다.
# 이 케이스는 엔진의 keychain 어댑터가 주입받는 프로퍼티 이름(environment)이 실제로 이 모양이라
# 하중이 있다. 여기가 뒤집히면 엔진 전체가 빌드되지 않는다.
P6ENV=$(mkfile "P6env.swift" 'let e = shell.environment')
check "engine/pattern6 unrelated environment (no false positive)" 0 no -- "$P6ENV"

P6ENVDECL=$(mkfile "P6envdecl.swift" 'private let environment: KeychainEnvironment')
check "engine/pattern6 injected environment property (no false positive)" 0 no -- "$P6ENVDECL"

# ── 패턴 6 우회 형태 (전부 발화해야 한다) ────────────────────────────────────
# 2단 별칭: 인접을 요구하던 옛 패턴이 놓치던 형태
P6ALIAS=$(mkfile "P6alias.swift" "$(printf 'let pi = ProcessInfo.processInfo\nlet h = pi.environment["HOME"]')")
check "engine/pattern6 two-step alias"  1 yes -- "$P6ALIAS"

# C 경로: 패턴 1-3이 이미 C API를 열거하므로 여섯째만 빠뜨리면 같은 파일의 컨벤션과 어긋난다
P6GETENV=$(mkfile "P6getenv.swift" 'let h = String(cString: getenv("HOME")!)')
check "engine/pattern6 getenv"          1 yes -- "$P6GETENV"

P6STRDUP=$(mkfile "P6strdup.swift" 'let d = strdup(getenv("HOME"))')
check "engine/pattern6 getenv via strdup" 1 yes -- "$P6STRDUP"

P6SETENV=$(mkfile "P6setenv.swift" 'setenv("HOME", "/tmp", 1)')
check "engine/pattern6 setenv"          1 yes -- "$P6SETENV"

# posix_spawn에 자식 환경으로 넘기는 environ은 정당하다 — 자기 루트를 읽는 것이 아니다.
# 이 케이스는 하중이 있다: 협조 슬라이스의 프로세스 그룹 스포너가 실제로 이 모양이며,
# environ을 금지 목록에 넣으면 그 브랜치가 머지되는 순간 빌드가 깨진다.
P6SPAWN=$(mkfile "P6spawn.swift" 'let rc = posix_spawn(&pid, path, &acts, &attr, argv, environ)')
check "engine/pattern6 environ passed to posix_spawn (no false positive)" 0 no -- "$P6SPAWN"

# 직접 초기화: .processInfo가 없어 옛 패턴의 선택적 중간 절로도 잡히지 않던 형태
P6INIT=$(mkfile "P6init.swift" 'let h = ProcessInfo().environment["HOME"]')
check "engine/pattern6 ProcessInfo() direct init" 1 yes -- "$P6INIT"

# 줄바꿈 분할: 이름 자체를 금지하므로 첫 줄에서 잡힌다. 줄 단위 스캐너가 인접을 요구하는 한
# 구조적으로 볼 수 없던 축이며, 소스 레벨 게이트가 아니라 여기서 닫히는 것이 이 변경의 요점이다.
P6SPLIT=$(mkfile "P6split.swift" "$(printf 'let h = ProcessInfo\n    .processInfo\n    .environment["HOME"]')")
check "engine/pattern6 newline-split chaining" 1 yes -- "$P6SPLIT"

# 안전 멤버로 그 자리에서 소비하는 형태는 면제된다 — 인스턴스가 살아남지 않으므로 .environment로
# 이어질 수 없다. 아래 둘은 다른 브랜치의 엔진 소스에 실재하는 용례이고, 면제하지 않으면
# 이 가드가 그 브랜치의 빌드를 막는다.
P6OTHER=$(mkfile "P6other.swift" 'let n = ProcessInfo.processInfo.processorCount')
check "engine/pattern6 safe member processorCount (no false positive)" 0 no -- "$P6OTHER"

P6PID=$(mkfile "P6pid.swift" 'let pid: Int32 = ProcessInfo.processInfo.processIdentifier')
check "engine/pattern6 safe member processIdentifier (no false positive)" 0 no -- "$P6PID"

# 별칭은 안전 멤버로 끝나지 않으므로 별칭이 만들어지는 그 줄에서 걸린다 — 다음 줄을 볼 필요가 없다.
P6ALIASBARE=$(mkfile "P6aliasbare.swift" 'let pi = ProcessInfo.processInfo')
check "engine/pattern6 bare instance alias" 1 yes -- "$P6ALIASBARE"

# ── 면제는 줄이 아니라 출현 단위다 ───────────────────────────────────────────
# 면제가 줄 전체에 걸려 있던 판본에서는 안전 멤버 이름을 같은 줄에 적기만 하면 위반이 통째로
# 면제됐고, 그렇게 통과하는 형태에 우회 의도가 필요하지 않았다. 아래 셋이 그 축을 든다 —
# 앞의 케이스들은 전부 「같은 줄에 안전 멤버가 없는」 쪽이라 이 축을 한 건도 덮지 않는다.
P6COMMA=$(mkfile "P6comma.swift" 'let n = ProcessInfo.processInfo.processorCount, h = ProcessInfo.processInfo.environment["HOME"]')
check "engine/pattern6 safe member and violation on one line" 1 yes -- "$P6COMMA"

# 칸 완전일치: 진단이 면제된 첫 출현이 아니라 **면제되지 않은** 출현을 가리켜야 한다.
# 안전 형태를 길이 보존으로 덮는 구현이라야 이 팔이 산다(지워 버리면 칸이 밀린다).
check_err "engine/pattern6 column points at the unexempted occurrence" 1 "$P6COMMA:1:53: error:" -- "$P6COMMA"

P6TRAIL=$(mkfile "P6trail.swift" 'let h = ProcessInfo.processInfo.environment["HOME"] // mirrors ProcessInfo.processInfo.processName')
check "engine/pattern6 trailing comment naming a safe member" 1 yes -- "$P6TRAIL"

P6LOG=$(mkfile "P6log.swift" 'log("host=\(ProcessInfo.processInfo.hostName) home=\(ProcessInfo.processInfo.environment["HOME"] ?? ""))")')
check "engine/pattern6 interpolated log mixing safe and unsafe" 1 yes -- "$P6LOG"

# 반대 방향 — 한 줄에 안전 소비가 여럿이어도 전부 면제된다. 출현 단위 판정이 오탐하지 않는
# 축이며, 여기가 뒤집히면 여러 값을 한 줄에서 읽는 정당한 코드가 빌드되지 않는다.
P6TWOSAFE=$(mkfile "P6twosafe.swift" 'let n = ProcessInfo.processInfo.processorCount, m = ProcessInfo.processInfo.physicalMemory')
check "engine/pattern6 two safe members on one line (no false positive)" 0 no -- "$P6TWOSAFE"

# 모듈 한정자가 앞에 붙어도 그 뒤가 안전 소비면 면제다.
P6QUAL=$(mkfile "P6qual.swift" 'let n = Foundation.ProcessInfo.processInfo.activeProcessorCount')
check "engine/pattern6 module-qualified safe member (no false positive)" 0 no -- "$P6QUAL"

# 안전 이름의 접미 확장은 안전 이름이 아니다. 면제가 이름 경계를 잃고 접두 일치로 내려앉으면
# 여기서 새고, 그 형태는 안전 멤버 이름을 그대로 담고 있어 눈으로는 정당해 보인다.
P6SUFFIX=$(mkfile "P6suffix.swift" 'let n = ProcessInfo.processInfo.processorCountX')
check "engine/pattern6 safe-name suffix extension is not exempt" 1 yes -- "$P6SUFFIX"

# 빈 argv → 배선 실패, exit 2
check "engine/empty argv"               2 no  --

# ── 테스트 모드 (--tests; 패턴 1-3만, 4·5·6 제외) ────────────────────────────
T1=$(mkfile "T1.swift" 'func b() -> String { NSHomeDirectory() }')
check "tests/pattern1 home-dir API"     1 yes -- --tests "$T1"

T2=$(mkfile "T2.swift" 'let a = kSecUseDataProtectionKeychain')
check "tests/pattern2 keychain"         1 yes -- --tests "$T2"

T3=$(mkfile "T3.swift" 'let p = "backups/last"')
check "tests/pattern3 backups slash"    1 yes -- --tests "$T3"

TGEN=$(mkfile "TGen.swift" 'd["ccSwapGeneration"] = 5')
check "tests/ccSwapGeneration excluded" 0 no  -- --tests "$TGEN"

TUI=$(mkfile "TUI.swift" 'import AppKit')
check "tests/UI import excluded"        0 no  -- --tests "$TUI"

# 테스트 타깃은 환경변수를 정당하게 읽는다(협력풀 포화 테스트가 그 예다) — 패턴 6은 엔진 전용.
# 넓어진 이름 목록 전체가 테스트 모드에서 제외되는지 함께 잰다 — 한 이름만 제외에서 새면
# 아직 쓰이지도 않은 테스트가 빌드 실패로 깨진다.
TENV=$(mkfile "TEnv.swift" 'let e = ProcessInfo.processInfo.environment["HOME"]')
check "tests/ProcessInfo.environment excluded" 0 no -- --tests "$TENV"

TGETENV=$(mkfile "TGetenv.swift" 'let h = String(cString: getenv("HOME")!)')
check "tests/getenv excluded"           0 no  -- --tests "$TGETENV"

TBARE=$(mkfile "TBare.swift" "$(printf 'let pi = ProcessInfo.processInfo\nlet e = pi.environment["HOME"]')")
check "tests/bare ProcessInfo alias excluded" 0 no -- --tests "$TBARE"

# 테스트 모드에서도 빈 argv는 배선 실패 → exit 2
check "tests/empty argv"                2 no  -- --tests

# ── 요약 ────────────────────────────────────────────────────────────────────
echo "test-guards: PASS=$PASS FAILS=$TOTAL_FAILS"
[ "$TOTAL_FAILS" -eq 0 ]
