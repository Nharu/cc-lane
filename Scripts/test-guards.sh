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

# ProcessInfo 없는 environment 접근자는 오탐하지 않음
P6ENV=$(mkfile "P6env.swift" 'let e = shell.environment')
check "engine/pattern6 unrelated environment (no false positive)" 0 no -- "$P6ENV"

# ProcessInfo의 다른 멤버는 오탐하지 않음
P6OTHER=$(mkfile "P6other.swift" 'let n = ProcessInfo.processInfo.processorCount')
check "engine/pattern6 ProcessInfo other member (no false positive)" 0 no -- "$P6OTHER"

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

# 테스트 타깃은 환경변수를 정당하게 읽는다(협력풀 포화 테스트가 그 예다) — 패턴 6은 엔진 전용
TENV=$(mkfile "TEnv.swift" 'let e = ProcessInfo.processInfo.environment["HOME"]')
check "tests/ProcessInfo.environment excluded" 0 no -- --tests "$TENV"

# 테스트 모드에서도 빈 argv는 배선 실패 → exit 2
check "tests/empty argv"                2 no  -- --tests

# ── 요약 ────────────────────────────────────────────────────────────────────
echo "test-guards: PASS=$PASS FAILS=$TOTAL_FAILS"
[ "$TOTAL_FAILS" -eq 0 ]
