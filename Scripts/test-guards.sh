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

PASS=0
TOTAL_FAILS=0

# mkfile <상대경로> <내용> — 픽스처 파일을 만들고 절대경로를 stdout으로 반환.
mkfile() {
    local f="$FIX/$1"
    mkdir -p "$(dirname "$f")"
    printf '%s\n' "$2" > "$f"
    printf '%s' "$f"
}

# check <레이블> <기대 종료코드> <칸요구: yes|no> -- <스캐너 인자...>
# 스캐너 stdout은 비어 있고 진단은 stderr로 나가므로 2>&1로 합쳐 캡처한다.
# 파이프를 쓰지 않아 rc는 스캐너의 종료 코드다($? 규율, $PIPESTATUS 불필요).
check() {
    local label="$1" exp_rc="$2" want_col="$3"; shift 3
    [ "${1:-}" = "--" ] && shift
    local err rc ok=1
    err="$(bash "$SCANNER" "$@" 2>&1)"; rc=$?
    [ "$rc" -ne "$exp_rc" ] && ok=0
    if [ "$want_col" = "yes" ] && ! printf '%s' "$err" | grep -qE ':[0-9]+:[0-9]+: error:'; then
        ok=0
    fi
    if [ "$ok" -eq 1 ]; then
        PASS=$((PASS + 1))
    else
        TOTAL_FAILS=$((TOTAL_FAILS + 1))
        echo "FAIL: $label — expected rc=$exp_rc col=$want_col, got rc=$rc" >&2
        [ -n "$err" ] && echo "      stderr: $err" >&2
    fi
}

# ── 엔진 모드 (플래그 없음; 5패턴 전부 + carve-out) ──────────────────────────
CLEAN=$(mkfile "Clean.swift" 'let answer = 42')
check "engine/clean"                    0 no  -- "$CLEAN"

P1=$(mkfile "P1.swift" 'func b() -> String { NSHomeDirectory() }')
check "engine/pattern1 home-dir API"    1 yes -- "$P1"

P2=$(mkfile "P2.swift" 'let a = kSecUseDataProtectionKeychain')
check "engine/pattern2 keychain"        1 yes -- "$P2"

P3=$(mkfile "P3.swift" 'let p = "backups/last"')
check "engine/pattern3 backups slash"   1 yes -- "$P3"

P4=$(mkfile "P4.swift" 'd["ccSwapGeneration"] = 5')
check "engine/pattern4 ccSwapGeneration" 1 yes -- "$P4"

P5=$(mkfile "P5.swift" 'import AppKit')
check "engine/pattern5 UI import"       1 yes -- "$P5"

# carve-out: 허용 파일 안의 ccSwapGeneration 리터럴은 면제(위치 전용)
ALLOW_OK=$(mkfile "Generation/LegacyGenerationProbe.swift" 'let g = doc["ccSwapGeneration"] as? Int ?? 0')
check "engine/carve-out allowed literal" 0 no  -- "$ALLOW_OK"

# 비허용 파일의 ccSwapGeneration 은 금지(패턴 4)
NONALLOW=$(mkfile "Other/Elsewhere.swift" 'let x = doc["ccSwapGeneration"]')
check "engine/non-allowed ccSwapGeneration" 1 yes -- "$NONALLOW"

# 허용 파일이라도 다른 금지 패턴(홈 디렉토리 API)은 여전히 잡힘
ALLOW_OTHER=$(mkfile "sub/Generation/LegacyGenerationProbe.swift" 'func h() -> String { NSHomeDirectory() }')
check "engine/allowed file other pattern" 1 yes -- "$ALLOW_OTHER"

# 엔진 자기 키 ccSwapLaneGeneration 은 패턴 4에 오발하지 않음
SELFKEY=$(mkfile "SelfKey.swift" 'let ccSwapLaneGeneration = 5')
check "engine/self key ccSwapLaneGeneration" 0 no -- "$SELFKEY"

# 빈 argv → 배선 실패, exit 2
check "engine/empty argv"               2 no  --

# ── 테스트 모드 (--tests; 패턴 1-3만, 4·5 제외) ──────────────────────────────
T1=$(mkfile "T1.swift" 'func b() -> String { NSHomeDirectory() }')
check "tests/pattern1 home-dir API"     1 yes -- --tests "$T1"

TGEN=$(mkfile "TGen.swift" 'd["ccSwapGeneration"] = 5')
check "tests/ccSwapGeneration excluded" 0 no  -- --tests "$TGEN"

TUI=$(mkfile "TUI.swift" 'import AppKit')
check "tests/UI import excluded"        0 no  -- --tests "$TUI"

# ── 요약 ────────────────────────────────────────────────────────────────────
echo "test-guards: PASS=$PASS FAILS=$TOTAL_FAILS"
[ "$TOTAL_FAILS" -eq 0 ]
