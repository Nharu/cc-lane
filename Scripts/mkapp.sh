#!/bin/bash
# cc-apply-check: v1
# CC Lane.app 조립 + 서명 + 서명 후 산출물 게이트.
#
# SwiftPM 은 .app 을 조립하지 않으므로 번들 레이아웃·Info.plist·LaunchAgent plist·codesign 은
# 이 스크립트가 소유한다. 게이트는 의도가 아니라 결과를 지킨다 — 서명이 끝난 산출물을 심문하므로
# entitlement 가 어떤 경로로 들어왔든(파일, 떠도는 플래그, 툴체인 변경) 잡는다. 노터라이즈는 하지
# 않는다. 설치와 로그인 항목 등록은 적용 모드만 한다.
#
# 사용법:
#   Scripts/mkapp.sh [--out DIR] [--identity NAME] [--skip-build]
#       release 빌드 → DIR/CC Lane.app 조립 → 서명 → 엄격 게이트. DIR 기본값은 .build/app.
#   Scripts/mkapp.sh --install --register-login-item [--identity NAME] [--out DIR] [--install-dir DIR] [--bin-dir DIR]
#       적용. 입력 스탬프를 넣어 빌드·서명 → 스테이징 사본 엄격 게이트 → 옛 설치본 정지 → 교체 →
#       BIN/cc-lane 링크 → 로그인 항목 등록 → 사후 조건 → 번들 CLI 로 발행 에이전트 재등록.
#       설치 이름은 cc-lane.app 이다. INSTALL 기본값은 /Applications, BIN 기본값은 사용자
#       데이터베이스의 홈 아래 .local/bin 이다.
#       CC_APPLY_CHECK 가 kickoff 또는 pre-apply 이면 적용 대신 점검만 한다 — 명령·서명 신원·설치
#       디렉토리 쓰기 권한·입력 스탬프·링크 자리를 읽고, 통과하면 마지막 줄 `cc-apply-check: ok` 와 0 으로
#       끝난다. 빌드·서명·설치·등록은 하지 않는다. 그 밖의 비어 있지 않은 값은 사용법 실패다.
#   Scripts/mkapp.sh --check-installed [--install-dir DIR] [--bin-dir DIR] [--launch-agents-dir DIR]
#       읽기 전용 프로브. 설치본·입력 스탬프·등록 상태·링크·발행 에이전트 고정 경로로 적용이 필요한지
#       판정한다. LaunchAgents 기본값은 사용자 데이터베이스의 홈 아래 Library/LaunchAgents 다.
#   Scripts/mkapp.sh --check APP [--allow-adhoc]
#       이미 있는 번들에 게이트만 적용한다(쓰기 없음). --allow-adhoc 은 개발 신원·타임스탬프
#       판정만 건너뛴다 — 자기 점검의 양성 대조군 전용이다.
#   Scripts/mkapp.sh --self-check
#       게이트 판별력 자기 점검. 위반을 심은 픽스처를 임시 디렉터리에 만들어 각각이 옳은 이유로
#       실패하는지 단언한다. 기본은 ad-hoc 서명만 쓰며, 개발 신원으로 서명하는 경우는
#       CC_LANE_SELF_CHECK_IDENTITY=1 일 때만 돌고(키체인 개인 키와 Apple 타임스탬프 서버를 쓴다)
#       그 밖에는 사유를 인쇄하고 SKIP 한다.
#
# 서명 신원: --identity > CC_LANE_SIGN_IDENTITY > 키체인 후보. 키체인 후보는 유효한 코드 서명 신원 가운데
# 이름이 `Apple Development:` 로 시작하는 것을 SHA-1 지문으로 중복을 지운 뒤, 정확히 하나일 때의 그 신원이다.
# 신원은 서명하는 모드(빌드·적용)와 적용 점검만 정하고, 정하지 못하면(후보 없음·둘 이상) 이유를 적고 3 으로
# 끝난다. 옵트인 자기 점검은 정하지 못하면 개발 신원 서명을 SKIP 하고, 프로브와 옵트인 없는 자기 점검은 신원을
# 정하지 않는다. 신원 목록을 읽는 security 실행 파일은 CC_LANE_SECURITY 로 바꿔 끼울 수 있다(시험용).
#
# 종료 코드: 0=통과 / 1=게이트 위반 또는 자기 점검 실패 / 2=사용법·배선 실패 / 3=서명 신원을 정하지 못함(후보
#   없음·둘 이상) 또는 키체인에 없음.
#   프로브 모드(--check-installed): 0=수렴 / 2=적용 필요 / 4=판정 불가(사용법·배선 실패 포함).
#   적용 모드(--install --register-login-item): 0=성공 / 1=사전 점검·감시 시간 초과·게이트·정지·등록·
#   사후 조건·발행 에이전트 등록 실패 / 2=사용법·배선 실패 / 3=서명 신원을 정하지 못함 또는 키체인에 없음.
#   실패한 단계를 되돌리지 않는다.
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
SELF="$HERE/$(basename "$0")"

APP_NAME="CC Lane"
APP_EXE="CCLaneApp"
CLI_EXE="cc-lane"
# 번들 식별자와 LaunchAgent 레이블은 같은 값이다. 앱 로그의 subsystem 네임스페이스를 따른다.
BUNDLE_ID="cc-lane.app"
MIN_MACOS="14.0"
# 코드 서명 신원 목록을 읽는 실행 파일. 없으면 PATH 의 security 다.
SECURITY="${CC_LANE_SECURITY:-security}"
# 설치본의 디렉토리 이름과 CLI 링크 이름. 문자열이 같아도 BUNDLE_ID 를 파일 이름으로 쓰지 않는다 —
# 파일 이름과 launchd 레이블을 묶지 않기 위해서다.
INSTALL_NAME="cc-lane.app"
LINK_NAME="cc-lane"
# 주기 발행 LaunchAgent 의 plist 파일 이름(`PublishAgentSpec.plistFileName`).
PUBLISH_AGENT_PLIST="cc-lane.usage-publisher.plist"

# 프로브 모드는 인자 해석보다 먼저 정한다. 그 모드의 사용법·배선 실패가 2(적용 필요)로 접히지
# 않고 4(판정 불가)로 끝나야 하기 때문이다.
PROBE=0
for _arg in "$@"; do
    [ "$_arg" = "--check-installed" ] && PROBE=1
done

WORK="$(mktemp -d "${TMPDIR:-/tmp}/cc-mkapp.XXXXXX")"
# 적용 2단계가 만든 스테이징 자리. 옛 번들을 그 안으로 옮긴 뒤에는 지우지 않고 경로를 남긴다.
STAGE=""
STAGE_KEEP=0
cleanup() {
    rm -rf "$WORK"
    [ -n "$STAGE" ] || return 0
    if [ "$STAGE_KEEP" -eq 1 ]; then
        echo "mkapp: 옛 번들이 스테이징 자리에만 남아 있어 지우지 않았습니다: $STAGE/old.app" >&2
    else
        rm -rf "$STAGE"
    fi
}
trap cleanup EXIT

undecidable() {
    echo "mkapp: 판정 불가 — $1" >&2
    exit 4
}

usage_fail() {
    [ "$PROBE" -eq 1 ] && undecidable "$1"
    echo "mkapp: $1" >&2
    echo "mkapp: 사용법: mkapp.sh [--out DIR] [--identity NAME] [--skip-build] | --check APP [--allow-adhoc] | --self-check | --install --register-login-item [--identity NAME] [--out DIR] [--install-dir DIR] [--bin-dir DIR] | --check-installed [--install-dir DIR] [--bin-dir DIR] [--launch-agents-dir DIR]" >&2
    exit 2
}

wiring_fail() {
    [ "$PROBE" -eq 1 ] && undecidable "$1"
    echo "mkapp: $1" >&2
    exit 2
}

apply_fail() {
    echo "mkapp: 적용 실패 — $1" >&2
    exit 1
}

# 프로브는 판정 불가(4), 적용은 실패(1)로 끝나는 공통 실패.
mode_fail() {
    [ "$PROBE" -eq 1 ] && undecidable "$1"
    apply_fail "$1"
}

# run_with_deadline <초> <stdout 파일> <stderr 파일> <명령...>
# 명령을 띄우고 감시자가 정해진 시간 뒤 내린다. 대상과 감시자를 모두 거둔다. 시간 초과는
# DEADLINE_HIT=1 로 알린다. /bin/bash 3.2 의 기본 기능만 쓴다 — timeout·gtimeout 은 기본 macOS 에
# 없다. 감시자의 대기는 1초 단위로 돈다.
DEADLINE_HIT=0
run_with_deadline() {
    local limit="$1" out="$2" err="$3" target watcher rc
    shift 3
    DEADLINE_HIT=0
    rm -f "$WORK/deadline-hit"
    "$@" >"$out" 2>"$err" </dev/null &
    target=$!
    (
        n=0
        while [ "$n" -lt "$limit" ]; do sleep 1; n=$((n + 1)); done
        : >"$WORK/deadline-hit"
        kill -TERM "$target" 2>/dev/null
        n=0
        while [ "$n" -lt 2 ] && kill -0 "$target" 2>/dev/null; do sleep 1; n=$((n + 1)); done
        kill -KILL "$target" 2>/dev/null
    ) </dev/null >/dev/null 2>&1 &
    watcher=$!
    wait "$target" 2>/dev/null; rc=$?
    kill -TERM "$watcher" 2>/dev/null
    wait "$watcher" 2>/dev/null
    [ -e "$WORK/deadline-hit" ] && DEADLINE_HIT=1
    return "$rc"
}

# ── 템플릿 ──────────────────────────────────────────────────────────────────

# write_info_plist <경로> <LSUIElement: true|false|absent|string> <버전>
# 자기 점검 픽스처도 이 함수로 만든다 — 실제 산출물과 같은 템플릿이어야 대조가 성립한다.
write_info_plist() {
    local lsui
    case "$2" in
        true)   lsui=$'\t<key>LSUIElement</key>\n\t<true/>' ;;
        false)  lsui=$'\t<key>LSUIElement</key>\n\t<false/>' ;;
        string) lsui=$'\t<key>LSUIElement</key>\n\t<string>true</string>' ;;
        absent) lsui="" ;;
        *) wiring_fail "write_info_plist: 모르는 LSUIElement 형태: $2" ;;
    esac
    cat > "$1" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleExecutable</key>
	<string>$APP_EXE</string>
	<key>CFBundleIdentifier</key>
	<string>$BUNDLE_ID</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>$APP_NAME</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>$3</string>
	<key>CFBundleVersion</key>
	<string>$3</string>
	<key>LSMinimumSystemVersion</key>
	<string>$MIN_MACOS</string>
$lsui
</dict>
</plist>
EOF
}

# write_agent_plist <경로> <KeepAlive: dict|true>
# KeepAlive 를 사전으로 두는 이유: SuccessfulExit=false 여야 크래시에만 재시작하고 사용자가 종료한
# 앱은 되살리지 않는다. 불리언 true 는 종료 버튼을 무력화한다.
write_agent_plist() {
    local keepalive
    case "$2" in
        dict) keepalive=$'\t<dict>\n\t\t<key>SuccessfulExit</key>\n\t\t<false/>\n\t</dict>' ;;
        true) keepalive=$'\t<true/>' ;;
        *) wiring_fail "write_agent_plist: 모르는 KeepAlive 형태: $2" ;;
    esac
    cat > "$1" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$BUNDLE_ID</string>
	<key>BundleProgram</key>
	<string>Contents/MacOS/$APP_EXE</string>
	<key>RunAtLoad</key>
	<true/>
	<key>KeepAlive</key>
$keepalive
	<key>ThrottleInterval</key>
	<integer>10</integer>
	<key>ProcessType</key>
	<string>Interactive</string>
	<key>LimitLoadToSessionType</key>
	<string>Aqua</string>
</dict>
</plist>
EOF
}

# ── 게이트 ──────────────────────────────────────────────────────────────────
# 각 위반은 고정 이유 문자열로 stderr 에 한 줄씩 보고한다. 자기 점검이 그 문자열로 「옳은 이유의
# 실패」를 단언하므로 문자열을 바꾸면 자기 점검도 함께 바꾼다.

VIOLATIONS=0
violate() {
    echo "mkapp: 위반 $1 — $2" >&2
    VIOLATIONS=$((VIOLATIONS + 1))
}

# gate_bundle <번들> <엄격: 1|0>
gate_bundle() {
    local app="$1" strict="$2"
    local info="$app/Contents/Info.plist"
    local agent="$app/Contents/Library/LaunchAgents/$BUNDLE_ID.plist"
    local f out err rc flags keys dv
    VIOLATIONS=0

    if [ ! -f "$info" ] || [ ! -f "$app/Contents/MacOS/$APP_EXE" ]; then
        violate "[번들 구조 누락]" "$app"
        return 1
    fi

    # 서명 판정이 먼저다. 서명 없는 산출물에서 entitlement 조회가 빈 출력으로 공허 통과하지 않도록,
    # 서명이 무효면 서명에 기대는 판정은 하지 않고 위반으로 끝낸다.
    local signed=1
    if ! err="$(codesign --verify --strict --deep "$app" 2>&1)"; then
        violate "[서명 없음 또는 무효]" "$app: $(printf '%s' "$err" | head -n 1)"
        signed=0
    fi

    if [ "$signed" -eq 1 ]; then
        for f in "$app/Contents/MacOS/"*; do
            [ -f "$f" ] || continue
            flags="$(codesign -d -v "$f" 2>&1 | sed -n 's/.*flags=0x[0-9a-fA-F]*(\([^)]*\)).*/\1/p' | head -n 1)"
            case ",$flags," in
                *,runtime,*) : ;;
                *) violate "[hardened runtime 없음]" "$f (flags=${flags:-없음})" ;;
            esac
        done

        # 부재를 단언한다. `:-` 형태는 deprecated 라 쓰지 않고, 형태 경고가 보이면 툴체인이 출력
        # 계약을 바꾼 신호이므로 통과로 읽지 않는다.
        for f in "$app" "$app/Contents/MacOS/"*; do
            [ -e "$f" ] || continue
            out="$(codesign -d --entitlements - --xml "$f" 2>"$WORK/ent.err")"; rc=$?
            err="$(cat "$WORK/ent.err")"
            if [ "$rc" -ne 0 ]; then
                violate "[entitlement 심문 실패]" "$f (rc=$rc): $(printf '%s' "$err" | head -n 1)"
                continue
            fi
            if printf '%s' "$err" | grep -qi 'deprecated'; then
                violate "[entitlement 심문 형태 경고]" "$f: $(printf '%s' "$err" | grep -i 'deprecated' | head -n 1)"
            fi
            if printf '%s' "$out" | grep -q '<key>'; then
                keys="$(printf '%s' "$out" | grep -o '<key>[^<]*</key>' | sed 's#</*key>##g' | paste -sd ',' -)"
                violate "[entitlement 존재: $keys]" "$f"
            fi
        done

        if [ "$strict" -eq 1 ]; then
            for f in "$app/Contents/MacOS/"*; do
                [ -f "$f" ] || continue
                dv="$(codesign -d -vv "$f" 2>&1)"
                printf '%s\n' "$dv" | grep -q '^Authority=Apple Development:' \
                    || violate "[개발 신원 아님]" "$f"
                printf '%s\n' "$dv" | grep -q '^Timestamp=' \
                    || violate "[타임스탬프 없음]" "$f"
            done
        fi
    fi

    # 액세서리 선언은 불리언 true 만 인정한다. 문자열 "true" 는 PlistBuddy 로는 같아 보이지만
    # LaunchServices 가 액세서리로 읽지 않는다.
    plutil -extract LSUIElement xml1 -o - "$info" 2>/dev/null | grep -q '<true/>' \
        || violate "[액세서리 선언 누락]" "$info"

    local agent_ok=1
    if [ ! -f "$agent" ]; then
        agent_ok=0
    else
        [ "$(plutil -extract Label raw -o - "$agent" 2>/dev/null)" = "$BUNDLE_ID" ] || agent_ok=0
        [ "$(plutil -extract BundleProgram raw -o - "$agent" 2>/dev/null)" = "Contents/MacOS/$APP_EXE" ] || agent_ok=0
        plutil -extract KeepAlive.SuccessfulExit xml1 -o - "$agent" 2>/dev/null | grep -q '<false/>' || agent_ok=0
        [ "$(plutil -extract LimitLoadToSessionType raw -o - "$agent" 2>/dev/null)" = "Aqua" ] || agent_ok=0
    fi
    [ "$agent_ok" -eq 1 ] || violate "[LaunchAgent 형태 위반]" "$agent"

    [ "$VIOLATIONS" -eq 0 ]
}

# ── 신원 ────────────────────────────────────────────────────────────────────

# identity_available <이름 또는 SHA-1> — 코드 서명 신원 목록(메타데이터)만 판독한다.
identity_available() {
    "$SECURITY" find-identity -v -p codesigning 2>/dev/null | grep -Fq -e "\"$1\"" -e " $1 "
}

# resolve_identity — 서명 신원을 IDENTITY 에 둔다. --identity > CC_LANE_SIGN_IDENTITY > 키체인 후보 순이고,
# 비어 있지 않은 이름만 낸다. 키체인 후보는 `find-identity -v -p codesigning` 의 유효 신원 가운데 이름이
# `Apple Development:` 로 시작하는 것을 SHA-1 지문으로 중복을 지운 뒤(같은 인증서가 키체인 둘에 있으면 두 줄로
# 나온다) 정확히 하나일 때만 쓴다. 정하지 못하면 IDENTITY 를 비우고 IDENTITY_REASON 에 이유를 둔 채 1 이다.
resolve_identity() {
    local candidates count
    IDENTITY=""
    IDENTITY_REASON=""
    if [ -n "$IDENTITY_ARG" ]; then
        IDENTITY="$IDENTITY_ARG"
        return 0
    fi
    if [ -n "${CC_LANE_SIGN_IDENTITY:-}" ]; then
        IDENTITY="$CC_LANE_SIGN_IDENTITY"
        return 0
    fi
    candidates="$("$SECURITY" find-identity -v -p codesigning 2>/dev/null \
        | sed -n 's/^[[:space:]]*[0-9][0-9]*)[[:space:]]*\([0-9A-Fa-f]\{40\}\)[[:space:]]*"\(Apple Development:[^"]*\)".*$/\1 \2/p' \
        | sort -u -k1,1)"
    count=0
    [ -n "$candidates" ] && count="$(printf '%s\n' "$candidates" | wc -l | tr -d '[:space:]')"
    case "$count" in
        1)
            IDENTITY="${candidates#* }"
            [ -n "$IDENTITY" ] && return 0
            IDENTITY_REASON="키체인 후보의 이름이 비어 있습니다" ;;
        0)
            IDENTITY_REASON="키체인에 Apple Development: 로 시작하는 유효한 코드 서명 신원이 없습니다 — --identity 나 CC_LANE_SIGN_IDENTITY 로 정하십시오" ;;
        *)
            IDENTITY_REASON="키체인에 Apple Development: 로 시작하는 유효한 코드 서명 신원이 ${count}개 있어 하나를 고를 수 없습니다 — --identity 나 CC_LANE_SIGN_IDENTITY 로 정하십시오" ;;
    esac
    return 1
}

# require_identity — 서명하는 모드와 적용 점검의 신원. 정하지 못했거나 키체인에 없으면 3 으로 끝난다. 정하지
# 못했으면 identity_available 을 부르지 않는다 — 빈 인자는 공백 두 칸 패턴이 되어 목록의 들여쓰기에 걸린다.
require_identity() {
    if ! resolve_identity; then
        echo "mkapp: 서명 신원을 정하지 못했습니다: $IDENTITY_REASON" >&2
        exit 3
    fi
    if ! identity_available "$IDENTITY"; then
        echo "mkapp: 서명 신원을 찾을 수 없습니다: $IDENTITY" >&2
        exit 3
    fi
    echo "mkapp: 서명 신원 — $IDENTITY" >&2
}

# ── 조립 ────────────────────────────────────────────────────────────────────

# build_app <출력 디렉터리> <신원> <빌드 건너뜀: 1|0> [입력 스탬프]
# 스탬프는 적용 모드만 넘긴다. 넘기지 않으면 기본 모드와 똑같은 명령만 돈다.
build_app() {
    local out_dir="$1" identity="$2" skip_build="$3" stamp="${4:-}"
    local bin version app

    if ! identity_available "$identity"; then
        echo "mkapp: 서명 신원을 찾을 수 없습니다: $identity" >&2
        exit 3
    fi

    cd "$ROOT" || wiring_fail "루트로 이동하지 못했습니다: $ROOT"
    if [ "$skip_build" -eq 0 ]; then
        swift build -c release >&2 || wiring_fail "swift build -c release 실패"
    fi
    bin="$(swift build -c release --show-bin-path)" || wiring_fail "빌드 산출물 경로를 해소하지 못했습니다"
    [ -x "$bin/$APP_EXE" ] || wiring_fail "실행 파일이 없습니다: $bin/$APP_EXE"
    [ -x "$bin/$CLI_EXE" ] || wiring_fail "실행 파일이 없습니다: $bin/$CLI_EXE"

    # 버전은 방금 빌드한 CLI 가 말하는 값이다. 이 분기는 환경도 자격증명도 읽지 않는다.
    version="$("$bin/$CLI_EXE" --version | sed -n "s/^$CLI_EXE //p")"
    [ -n "$version" ] || wiring_fail "CLI 의 --version 출력에서 버전을 읽지 못했습니다"

    mkdir -p "$out_dir" || wiring_fail "출력 디렉터리를 만들지 못했습니다: $out_dir"
    app="$(cd "$out_dir" && pwd)/$APP_NAME.app"
    rm -rf "$app"
    mkdir -p "$app/Contents/MacOS" "$app/Contents/Library/LaunchAgents"
    cp "$bin/$APP_EXE" "$app/Contents/MacOS/$APP_EXE"
    cp "$bin/$CLI_EXE" "$app/Contents/MacOS/$CLI_EXE"
    write_info_plist "$app/Contents/Info.plist" true "$version"
    # 서명 전에 넣어야 서명이 이 값을 봉인한다. 서명 뒤에 넣으면 서명이 깨진다.
    if [ -n "$stamp" ]; then
        plutil -insert CCLaneBuildInputs -string "$stamp" "$app/Contents/Info.plist" \
            || wiring_fail "Info.plist 에 입력 스탬프를 넣지 못했습니다"
    fi
    write_agent_plist "$app/Contents/Library/LaunchAgents/$BUNDLE_ID.plist" dict
    plutil -lint -s "$app/Contents/Info.plist" "$app/Contents/Library/LaunchAgents/$BUNDLE_ID.plist" \
        || wiring_fail "plist 검사 실패"

    # 안쪽부터 서명한다. entitlement 인자는 어떤 경로로도 넘기지 않고 --deep 서명도 쓰지 않는다.
    if [ -n "$stamp" ]; then
        sign_with_deadline "$identity" "$app/Contents/MacOS/$CLI_EXE"
        sign_with_deadline "$identity" "$app"
    else
        codesign --force --options runtime --timestamp --sign "$identity" "$app/Contents/MacOS/$CLI_EXE" >&2 \
            || { echo "mkapp: 서명 실패: $app/Contents/MacOS/$CLI_EXE" >&2; exit 1; }
        codesign --force --options runtime --timestamp --sign "$identity" "$app" >&2 \
            || { echo "mkapp: 서명 실패: $app" >&2; exit 1; }
    fi

    if ! gate_bundle "$app" 1; then
        echo "mkapp: 게이트 실패 — 위반 $VIOLATIONS 건: $app" >&2
        exit 1
    fi
    echo "mkapp: 서명·게이트 통과 $version — $app"
}

# sign_with_deadline <신원> <경로> — 적용 모드의 서명. 키체인 허용 창은 무인 실행에서 아무도 답하지
# 않으므로 300초에서 끊고 이유를 남긴다.
sign_with_deadline() {
    local rc
    run_with_deadline 300 "$WORK/sign.out" "$WORK/sign.err" \
        codesign --force --options runtime --timestamp --sign "$1" "$2"
    rc=$?
    cat "$WORK/sign.err" >&2
    if [ "$DEADLINE_HIT" -eq 1 ]; then
        apply_fail "서명이 300초 안에 끝나지 않았습니다(키체인 허용 창을 기다렸을 수 있습니다): $2"
    fi
    [ "$rc" -eq 0 ] || apply_fail "서명 실패: $2"
}

# ── 설치 경로·입력 스탬프 ───────────────────────────────────────────────────

# account_home — 사용자 데이터베이스의 홈을 stdout 에 낸다. 절대 경로를 얻지 못하면 1 이다.
account_home() {
    local home
    home="$(dscl . -read "/Users/$(id -un)" NFSHomeDirectory 2>/dev/null \
        | sed -e 's/^NFSHomeDirectory:[[:space:]]*//' -e 's/^[[:space:]]*//' | sed -n '/./{p;q;}')"
    case "$home" in
        /*) printf '%s\n' "$home" ;;
        *) return 1 ;;
    esac
}

# resolve_install_paths — INSTALL_DIR·BIN_DIR 를 고정하고, 프로브면 LAUNCH_AGENTS_DIR 도 고정한다. 링크
# 텍스트를 바이트 단위로 비교하므로 설치 디렉토리는 심볼릭 링크를 푼 절대 경로로 고정하고, 이후 모든
# 경로를 이 값으로 만든다. BIN 기본값은 $HOME 이 아니라 사용자 데이터베이스의 홈이다 — 앱이 치유하는
# 링크와 같은 파일이어야 한다. 발행 등록기는 HOME 이 계정 홈과 같아야 등록하므로 LaunchAgents 기본값도
# 같은 홈 아래다.
resolve_install_paths() {
    local dir="${INSTALL_DIR_ARG:-/Applications}" home
    INSTALL_DIR="$(CDPATH='' cd -- "$dir" 2>/dev/null && pwd -P)"
    [ -n "$INSTALL_DIR" ] || mode_fail "설치 디렉토리를 찾을 수 없습니다: $dir"
    if [ -n "$BIN_DIR_ARG" ]; then
        BIN_DIR="$BIN_DIR_ARG"
        case "$BIN_DIR" in
            /*) : ;;
            *) BIN_DIR="$(pwd -P)/$BIN_DIR" ;;
        esac
    else
        home="$(account_home)" || mode_fail "사용자 데이터베이스에서 홈 디렉토리를 얻지 못했습니다"
        BIN_DIR="$home/.local/bin"
    fi
    [ "$PROBE" -eq 1 ] || return 0
    if [ -n "$LAUNCH_AGENTS_DIR_ARG" ]; then
        LAUNCH_AGENTS_DIR="$LAUNCH_AGENTS_DIR_ARG"
        case "$LAUNCH_AGENTS_DIR" in
            /*) : ;;
            *) LAUNCH_AGENTS_DIR="$(pwd -P)/$LAUNCH_AGENTS_DIR" ;;
        esac
    else
        home="$(account_home)" || mode_fail "사용자 데이터베이스에서 홈 디렉토리를 얻지 못했습니다"
        LAUNCH_AGENTS_DIR="$home/Library/LaunchAgents"
    fi
}

# stamp_inputs — 이 트리를 설치하면 나올 번들의 입력 스탬프를 stdout 에 낸다. 네 입력 경로의 HEAD
# 객체 id 를 이 순서로 `,` 로 잇는다. 1=계산할 수 없음, 3=입력 경로가 더러움.
# 물려받은 git 환경 변수가 다른 저장소를 가리키면 적용과 프로브가 함께 그 저장소를 재고도 서로
# 맞을 수 있으므로 지우고, ROOT 가 저장소 최상위인지 확인한다.
stamp_inputs() (
    unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_COMMON_DIR
    cd "$ROOT" 2>/dev/null || exit 1
    top="$(git rev-parse --show-toplevel 2>/dev/null)" || exit 1
    [ "$top" = "$(pwd -P)" ] || exit 1
    ids="$(GIT_OPTIONAL_LOCKS=0 git rev-parse HEAD:Package.swift HEAD:Sources HEAD:Plugins HEAD:Scripts/mkapp.sh 2>/dev/null)" \
        || exit 1
    dirty="$(GIT_OPTIONAL_LOCKS=0 git status --porcelain --untracked-files=all -- Package.swift Sources Plugins Scripts/mkapp.sh 2>/dev/null)" \
        || exit 1
    [ -z "$dirty" ] || exit 3
    printf '%s\n' "$ids" | paste -sd ',' -
)

# ── 프로세스·launchd ────────────────────────────────────────────────────────

# exe_path_of <pid> — 실행 파일의 실제 경로. `ps -o comm=` 은 argv[0] 을 내므로 launchd 가
# BundleProgram 으로 띄운 설치본이 상대 경로로 보인다. 얻지 못하면 빈 문자열이다.
exe_path_of() {
    lsof -p "$1" -a -d txt -Fn 2>/dev/null | sed -n 's/^n//p' | head -n 1
}

# scan_app_processes <실행 파일 경로> — 이름이 APP_EXE 인 프로세스를 실제 경로로 가른다.
# MATCH_PIDS 는 그 경로로 도는 pid, OTHER_COUNT 는 다른 경로(또는 경로를 못 얻은 살아 있는 pid)의 수다.
MATCH_PIDS=""
OTHER_COUNT=0
scan_app_processes() {
    local want="$1" pid path pids
    MATCH_PIDS=""
    OTHER_COUNT=0
    pids="$(pgrep -x "$APP_EXE" 2>/dev/null)"
    while IFS= read -r pid; do
        [ -n "$pid" ] || continue
        path="$(exe_path_of "$pid")"
        if [ -z "$path" ]; then
            kill -0 "$pid" 2>/dev/null && OTHER_COUNT=$((OTHER_COUNT + 1))
        elif [ "$path" = "$want" ]; then
            MATCH_PIDS="${MATCH_PIDS:+$MATCH_PIDS }$pid"
        else
            OTHER_COUNT=$((OTHER_COUNT + 1))
        fi
    done <<EOF
$pids
EOF
}

# job_running — 잡이 `state = running` 이면 0 이고 JOB_PID 에 pid 를 둔다.
JOB_PID=""
job_running() {
    local state
    JOB_PID=""
    run_with_deadline 10 "$WORK/job.out" "$WORK/job.err" launchctl print "gui/$(id -u)/$BUNDLE_ID" || return 1
    state="$(sed -n 's/^[[:space:]]*state = //p' "$WORK/job.out" | head -n 1)"
    [ "$state" = running ] || return 1
    JOB_PID="$(sed -n 's/^[[:space:]]*pid = \([0-9][0-9]*\)[[:space:]]*$/\1/p' "$WORK/job.out" | head -n 1)"
    [ -n "$JOB_PID" ]
}

job_loaded() {
    run_with_deadline 10 "$WORK/job.out" "$WORK/job.err" launchctl print "gui/$(id -u)/$BUNDLE_ID"
}

# wait_job_running <초> — 1초 간격으로 잡이 뜨기를 기다린다.
wait_job_running() {
    local n=0
    while :; do
        job_running && return 0
        [ "$n" -ge "$1" ] && return 1
        sleep 1
        n=$((n + 1))
    done
}

# ── 프로브 ──────────────────────────────────────────────────────────────────

# probe_installed — 위에서부터 처음 걸리는 줄이 결과다. 순서도 판정의 일부다: 번들 구조와 스탬프를
# 확인한 뒤에야 설치본의 실행 파일을 부른다. 스탬프 없는 번들은 이 명령이 설치한 것이 아니므로
# argv 모드를 가졌다고 믿을 수 없다. launchctl·환경 변수·게이트는 직접 판정에 쓰지 않는다 — 발행
# 에이전트의 상태는 설치본 CLI 의 읽기 전용 `publish-agent status` 에 묻고, 그 종료 코드만 쓴다.
# WORK 밖에는 쓰지 않는다.
probe_installed() {
    local B="$INSTALL_DIR/$INSTALL_NAME" L="$BIN_DIR/$LINK_NAME"
    local agent="$LAUNCH_AGENTS_DIR/$PUBLISH_AGENT_PLIST"
    local stamp rc installed token pinned agent_rc agent_state

    stamp="$(stamp_inputs)"; rc=$?
    case "$rc" in
        0) : ;;
        3) undecidable "입력 경로(Package.swift Sources Plugins Scripts/mkapp.sh)에 수정되었거나 추적되지 않는 파일이 있습니다" ;;
        *) undecidable "입력 스탬프를 계산할 수 없습니다 — git 작업 트리의 최상위가 아니거나 git 을 쓸 수 없습니다: $ROOT" ;;
    esac

    if [ -e "$L" ] && [ ! -L "$L" ]; then
        undecidable "링크 자리에 심볼릭 링크가 아닌 것이 있습니다: $L"
    fi

    if [ ! -f "$B/Contents/Info.plist" ] \
        || [ ! -f "$B/Contents/MacOS/$APP_EXE" ] || [ ! -x "$B/Contents/MacOS/$APP_EXE" ] \
        || [ ! -f "$B/Contents/MacOS/$CLI_EXE" ] || [ ! -x "$B/Contents/MacOS/$CLI_EXE" ]; then
        echo "mkapp: 적용 필요 — 설치본이 없거나 구조가 불완전합니다: $B" >&2
        exit 2
    fi

    installed="$(plutil -extract CCLaneBuildInputs raw -o - "$B/Contents/Info.plist" 2>/dev/null)"
    if [ -z "$installed" ]; then
        echo "mkapp: 적용 필요 — 설치본에 입력 스탬프가 없습니다: $B" >&2
        exit 2
    fi

    run_with_deadline 10 "$WORK/status.out" "$WORK/status.err" "$B/Contents/MacOS/$APP_EXE" --login-item-status
    rc=$?
    [ "$DEADLINE_HIT" -eq 0 ] || undecidable "로그인 항목 상태 조회가 10초 안에 끝나지 않았습니다"
    [ "$rc" -eq 0 ] || undecidable "로그인 항목 상태 조회가 $rc 로 끝났습니다"
    token="$(head -n 1 "$WORK/status.out")"
    case "$token" in
        enabled|notRegistered|notFound) : ;;
        requiresApproval) undecidable "로그인 항목이 사람의 승인을 기다립니다(requiresApproval)" ;;
        *) undecidable "알 수 없는 로그인 항목 상태: $token" ;;
    esac

    if [ "$installed" != "$stamp" ]; then
        echo "mkapp: 적용 필요 — 설치본의 입력 스탬프가 이 트리와 다릅니다" >&2
        exit 2
    fi
    case "$token" in
        notRegistered|notFound)
            echo "mkapp: 적용 필요 — 로그인 항목이 등록돼 있지 않습니다($token)" >&2
            exit 2 ;;
    esac
    if [ ! -L "$L" ] || [ "$(readlink "$L")" != "$B/Contents/MacOS/$CLI_EXE" ]; then
        echo "mkapp: 적용 필요 — 링크가 없거나 설치본을 가리키지 않습니다: $L" >&2
        exit 2
    fi

    # 발행 에이전트. 적용이 번들 CLI 로 다시 등록하므로 plist 가 그 경로를 고정해야 수렴이다. 고정
    # 경로가 같아도 status 1(설치 안 됨·반쯤 설치됨)은 등록기가 옛 잡을 내린 뒤 죽은 상태라 적용 필요다.
    # status 의 stdout 은 토큰을 담으므로 내보내지 않는다.
    pinned="$(plutil -extract ProgramArguments.0 raw -o - "$agent" 2>/dev/null)"
    run_with_deadline 10 "$WORK/agent.out" "$WORK/agent.err" "$B/Contents/MacOS/$CLI_EXE" publish-agent status
    agent_rc=$?
    if [ "$DEADLINE_HIT" -eq 1 ]; then
        agent_state="publish-agent status 가 10초 안에 끝나지 않음"
    else
        agent_state="publish-agent status 종료 $agent_rc"
    fi
    if [ "$pinned" != "$B/Contents/MacOS/$CLI_EXE" ]; then
        if [ ! -e "$agent" ]; then
            pinned="plist 없음"
        elif [ -z "$pinned" ]; then
            pinned="plist 해석 불가"
        fi
        echo "mkapp: 적용 필요 — 발행 에이전트가 번들 CLI 를 고정하지 않습니다(고정: $pinned, $agent_state): $agent" >&2
        exit 2
    fi
    [ "$DEADLINE_HIT" -eq 0 ] || undecidable "발행 에이전트 상태 조회가 10초 안에 끝나지 않았습니다"
    case "$agent_rc" in
        0|3|4) : ;;
        1)
            echo "mkapp: 적용 필요 — 발행 에이전트가 올라가 있지 않습니다($agent_state: $(head -n 1 "$WORK/agent.err"))" >&2
            exit 2 ;;
        *) undecidable "발행 에이전트 상태 조회가 $agent_rc 로 끝났습니다" ;;
    esac
    echo "mkapp: 수렴 — $B"
    exit 0
}

# ── 적용 ────────────────────────────────────────────────────────────────────

# install_and_register — 사전 점검 → 빌드·서명·스테이징 → 정지 → 교체 → 링크 → 등록 → 사후 조건 →
# 발행 에이전트 → 완료. GUI 인스턴스를 띄우는 것은 새 등록의 RunAtLoad 하나뿐이다. 등록 명령으로 실행
# 파일을 부르는 프로세스는 argv 모드라 메뉴바를 그리지 않고 잠금을 잡지 않는다. 발행 에이전트 등록은
# 앱 실행 파일이 아니라 CLI 실행 파일을 부르므로 프로세스 검사와 겹치지 않는다.
install_and_register() {
    local B="$INSTALL_DIR/$INSTALL_NAME" L="$BIN_DIR/$LINK_NAME"
    local exe="$INSTALL_DIR/$INSTALL_NAME/Contents/MacOS/$APP_EXE"
    local stamp rc entry pid n token tmp

    # 1. 사전 점검 — 아무것도 바꾸지 않는다.
    require_identity
    stamp="$(stamp_inputs)"; rc=$?
    case "$rc" in
        0) : ;;
        3) apply_fail "입력 경로(Package.swift Sources Plugins Scripts/mkapp.sh)에 수정되었거나 추적되지 않는 파일이 있습니다" ;;
        *) apply_fail "입력 스탬프를 계산할 수 없습니다: $ROOT" ;;
    esac
    if [ -e "$L" ] && [ ! -L "$L" ]; then
        apply_fail "링크 자리에 심볼릭 링크가 아닌 것이 있어 덮어쓰지 않습니다: $L"
    fi
    scan_app_processes "$exe"
    [ "$OTHER_COUNT" -eq 0 ] || apply_fail "설치 경로가 아닌 곳에서 도는 $APP_EXE 가 있습니다"
    if [ ! -e "$B" ] && job_loaded; then
        apply_fail "설치본이 없는데 $BUNDLE_ID 잡이 적재돼 있습니다"
    fi
    for entry in "$INSTALL_DIR"/.cc-lane-install.*; do
        [ -e "$entry" ] || continue
        [ -e "$entry/old.app" ] && apply_fail "앞선 적용이 남긴 옛 번들이 있습니다: $entry/old.app"
        rm -rf "$entry" || apply_fail "앞선 적용이 남긴 스테이징 자리를 지우지 못했습니다: $entry"
    done

    # 2. 빌드·서명·스테이징. 실행 중인 앱과 등록에 닿지 않으므로 정지보다 앞에 둔다.
    build_app "$OUT_DIR" "$IDENTITY" 0 "$stamp"
    STAGE="$(mktemp -d "$INSTALL_DIR/.cc-lane-install.XXXXXX")" || { STAGE=""; apply_fail "스테이징 자리를 만들지 못했습니다: $INSTALL_DIR"; }
    mkdir "$STAGE/new" && ditto "$OUT_DIR/$APP_NAME.app" "$STAGE/new/$INSTALL_NAME" \
        || apply_fail "스테이징 사본을 만들지 못했습니다"
    if ! gate_bundle "$STAGE/new/$INSTALL_NAME" 1; then
        apply_fail "스테이징 사본의 게이트 실패 — 위반 $VIOLATIONS 건"
    fi

    # 3. 정지. 이 명령이 설치한 번들이면 옛 바이너리로 등록을 해제하고, 그렇지 않은 번들의 잡은 내린다.
    if [ -d "$B" ]; then
        if [ -n "$(plutil -extract CCLaneBuildInputs raw -o - "$B/Contents/Info.plist" 2>/dev/null)" ]; then
            run_with_deadline 15 "$WORK/unreg.out" "$WORK/unreg.err" "$exe" --unregister-login-item
            rc=$?
            [ "$DEADLINE_HIT" -eq 0 ] || apply_fail "옛 설치본의 등록 해제가 15초 안에 끝나지 않았습니다"
            [ "$rc" -eq 0 ] || apply_fail "옛 설치본의 등록 해제 실패(rc=$rc): $(head -n 1 "$WORK/unreg.err")"
        elif job_loaded; then
            run_with_deadline 15 "$WORK/bootout.out" "$WORK/bootout.err" launchctl bootout "gui/$(id -u)/$BUNDLE_ID"
            rc=$?
            [ "$DEADLINE_HIT" -eq 0 ] && [ "$rc" -eq 0 ] \
                || apply_fail "옛 설치본의 잡을 내리지 못했습니다(rc=$rc): $(head -n 1 "$WORK/bootout.err")"
        fi
    fi
    scan_app_processes "$exe"
    for pid in $MATCH_PIDS; do
        kill -TERM "$pid" 2>/dev/null
    done
    n=0
    while [ -n "$MATCH_PIDS" ]; do
        [ "$n" -ge 15 ] && apply_fail "설치 경로의 $APP_EXE 가 15초 안에 끝나지 않았습니다: $MATCH_PIDS"
        sleep 1
        n=$((n + 1))
        scan_app_processes "$exe"
    done

    # 4. 교체. 같은 볼륨 안의 이름 바꾸기다. 옛 번들을 옮긴 뒤 실패하면 그 자리를 남긴다.
    if [ -e "$B" ]; then
        mv "$B" "$STAGE/old.app" || apply_fail "옛 번들을 옮기지 못했습니다: $B"
        STAGE_KEEP=1
    fi
    mv "$STAGE/new/$INSTALL_NAME" "$B" || apply_fail "새 번들을 제자리에 놓지 못했습니다: $B"
    STAGE_KEEP=0
    rm -rf "$STAGE"
    STAGE=""

    # 5. 링크. 같은 디렉토리의 임시 링크를 옮긴다. `mv -h` 는 대상이 디렉토리를 가리키는 링크여도
    # 따라 들어가지 않고 링크 자체를 바꾼다.
    mkdir -p "$BIN_DIR" || apply_fail "링크 디렉토리를 만들지 못했습니다: $BIN_DIR"
    tmp="$BIN_DIR/.$LINK_NAME.mkapp.$$"
    rm -f "$tmp"
    ln -s "$B/Contents/MacOS/$CLI_EXE" "$tmp" || apply_fail "임시 링크를 만들지 못했습니다: $tmp"
    mv -f -h "$tmp" "$L" || { rm -f "$tmp"; apply_fail "링크를 바꾸지 못했습니다: $L"; }

    # 6. 등록. 직접 실행이 잡을 적재하지 못했을 때만 open 경유로 다시 등록한다.
    run_with_deadline 15 "$WORK/reg.out" "$WORK/reg.err" "$exe" --register-login-item
    [ "$DEADLINE_HIT" -eq 0 ] || apply_fail "로그인 항목 등록이 15초 안에 끝나지 않았습니다"
    token="$(head -n 1 "$WORK/reg.out")"
    [ "$token" = requiresApproval ] \
        && apply_fail "로그인 항목이 사람의 승인을 기다립니다 — 시스템 설정의 로그인 항목에서 cc-lane 을 허용한 뒤 다시 적용합니다"
    if wait_job_running 10; then
        echo "mkapp: 등록 경로 — 직접 실행" >&2
    else
        run_with_deadline 15 "$WORK/unreg.out" "$WORK/unreg.err" "$exe" --unregister-login-item
        [ "$DEADLINE_HIT" -eq 0 ] || apply_fail "등록 해제가 15초 안에 끝나지 않았습니다"
        rm -f "$WORK/reg.out" "$WORK/reg.err"
        run_with_deadline 15 "$WORK/open.out" "$WORK/open.err" \
            open -n -W --stdout "$WORK/reg.out" --stderr "$WORK/reg.err" -a "$B" --args --register-login-item
        [ "$DEADLINE_HIT" -eq 0 ] || apply_fail "open 경유 등록이 15초 안에 끝나지 않았습니다"
        token="$(head -n 1 "$WORK/reg.out" 2>/dev/null)"
        [ "$token" = requiresApproval ] \
            && apply_fail "로그인 항목이 사람의 승인을 기다립니다 — 시스템 설정의 로그인 항목에서 cc-lane 을 허용한 뒤 다시 적용합니다"
        wait_job_running 15 || apply_fail "등록 뒤 잡이 적재되지 않았습니다(상태: ${token:-없음})"
        echo "mkapp: 등록 경로 — open 경유" >&2
    fi

    # 7. 사후 조건(최대 20초). 잡이 돌고, 설치 경로의 프로세스가 정확히 그 pid 하나이고, 다른 경로가 없다.
    n=0
    while :; do
        if job_running; then
            scan_app_processes "$exe"
            [ "$OTHER_COUNT" -eq 0 ] && [ "$MATCH_PIDS" = "$JOB_PID" ] && break
        fi
        [ "$n" -ge 20 ] \
            && apply_fail "사후 조건 실패 — 잡 pid ${JOB_PID:-없음}, 설치 경로의 프로세스 ${MATCH_PIDS:-없음}, 다른 경로 $OTHER_COUNT 개"
        sleep 1
        n=$((n + 1))
    done

    # 8. 발행 에이전트. 매 설치마다 번들 안의 CLI 로 다시 등록한다 — 교체가 옛 번들을 치웠으므로
    # 그 번들이나 다른 사본을 고정한 발행기를 남기지 않기 위해서다. 0 은 등록, 4 는 추적기 결함과 함께
    # 등록이다. 등록기는 옛 잡을 내린 뒤 plist 를 쓰고 올리므로 실패하면 발행 에이전트가 내려간 채일 수
    # 있다. 되돌리지 않고 그 상태를 실패 줄에 함께 남긴다. 6단계가 띄운 앱도 시작할 때 같은 등록기로
    # 에이전트를 확인하고, 둘은 등록 잠금으로 줄을 선다. 기한은 앱 쪽 등록이 잠금을 쥘 수 있는 시간(옛
    # 잡의 종료 대기 7초, bootstrap 재시도 2초, 첫 실행 줄 대기 20초와 launchctl 호출)에 이 등록의 시간을
    # 더한 값을 덮는다.
    run_with_deadline 70 "$WORK/agent.out" "$WORK/agent.err" "$B/Contents/MacOS/$CLI_EXE" publish-agent register
    rc=$?
    if [ "$DEADLINE_HIT" -eq 1 ]; then
        publish_agent_fail "발행 에이전트 등록이 70초 안에 끝나지 않았습니다"
    fi
    case "$rc" in
        0) : ;;
        4) echo "mkapp: 발행 에이전트 등록 — 추적기 결함과 함께 등록됐습니다(rc=4)" >&2 ;;
        *) publish_agent_fail "발행 에이전트 등록 실패(rc=$rc)" ;;
    esac

    # 9. 실패한 단계는 되돌리지 않는다.
    echo "mkapp: 적용 완료 — $B (pid $JOB_PID)"
    exit 0
}

# apply_check — 적용 모드의 점검. 적용이 기대는 전제만 읽고 아무것도 쓰거나 바꾸지 않는다. 실패는
# 적용과 같은 종료 코드(1 사전 점검 실패, 3 서명 신원 부재)로 끝나고, 통과하면 stdout 마지막 줄이
# `cc-apply-check: ok` 다.
apply_check() {
    local B="$INSTALL_DIR/$INSTALL_NAME" L="$BIN_DIR/$LINK_NAME"
    local cmd rc

    for cmd in swift codesign "$SECURITY" plutil ditto dscl launchctl git ps pgrep ln open; do
        command -v "$cmd" >/dev/null 2>&1 || apply_fail "점검: 명령이 없습니다: $cmd"
    done
    require_identity
    [ -w "$INSTALL_DIR" ] || apply_fail "점검: 설치 디렉토리에 쓸 수 없습니다: $INSTALL_DIR"
    stamp_inputs >/dev/null; rc=$?
    case "$rc" in
        0) : ;;
        3) apply_fail "점검: 입력 경로(Package.swift Sources Plugins Scripts/mkapp.sh)에 수정되었거나 추적되지 않는 파일이 있습니다" ;;
        *) apply_fail "점검: 입력 스탬프를 계산할 수 없습니다: $ROOT" ;;
    esac
    if [ -e "$L" ] && [ ! -L "$L" ]; then
        apply_fail "점검: 링크 자리에 심볼릭 링크가 아닌 것이 있어 덮어쓰지 않습니다: $L"
    fi
    echo "mkapp: 점검 통과 — 설치 자리 $B, 링크 $L"
    echo "cc-apply-check: ok"
    exit 0
}

# publish_agent_fail <사유> — 발행 에이전트 등록 실패. 등록의 stderr 첫 줄과 다시 읽은
# `publish-agent status` 의 종료 코드(또는 기한 초과)를 같은 적용 실패 줄에 남긴다. status 의 stdout 은
# 토큰을 담으므로 내보내지 않는다.
publish_agent_fail() {
    local cli="$INSTALL_DIR/$INSTALL_NAME/Contents/MacOS/$CLI_EXE" first state rc
    first="$(head -n 1 "$WORK/agent.err" 2>/dev/null)"
    run_with_deadline 10 "$WORK/agent-status.out" "$WORK/agent-status.err" "$cli" publish-agent status
    rc=$?
    if [ "$DEADLINE_HIT" -eq 1 ]; then
        state="publish-agent status 가 10초 안에 끝나지 않음"
    else
        state="publish-agent status 종료 $rc"
    fi
    apply_fail "$1: ${first:-stderr 없음} — 발행 에이전트 상태: $state"
}

# ── 자기 점검 ───────────────────────────────────────────────────────────────

run_self_check() {
    local identity=""
    local FIX="$WORK/fix" OUTF="$WORK/.stdout" ERRF="$WORK/.stderr"
    local HELLO="$WORK/hello"
    local PASS=0 FAILS=0 SKIP=0
    local ENT_KAG="$WORK/kag.entitlements" ENT_SBX="$WORK/sandbox.entitlements"
    local app rc
    mkdir -p "$FIX"

    # 픽스처 실행 파일은 직접 컴파일한다. 시스템 바이너리를 복사하면 arm64e 라 재서명 후 실행되지
    # 않을 수 있다.
    printf 'int main(void){return 0;}\n' > "$WORK/hello.c"
    if ! xcrun clang -o "$HELLO" "$WORK/hello.c" 2>"$ERRF" && ! cc -o "$HELLO" "$WORK/hello.c" 2>"$ERRF"; then
        wiring_fail "픽스처 실행 파일을 컴파일하지 못했습니다: $(head -n 1 "$ERRF")"
    fi

    cat > "$ENT_KAG" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>keychain-access-groups</key>
	<array>
		<string>ABCDE12345.cc-lane</string>
	</array>
</dict>
</plist>
EOF
    cat > "$ENT_SBX" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>com.apple.security.app-sandbox</key>
	<true/>
</dict>
</plist>
EOF

    # _record <레이블> <ok(0|1)> <rc> <err>
    _record() {
        if [ "$2" -eq 1 ]; then
            PASS=$((PASS + 1))
        else
            FAILS=$((FAILS + 1))
            echo "FAIL: $1 (rc=$3)" >&2
            [ -n "$4" ] && echo "      stderr: $4" >&2
        fi
    }

    # prep <레이블> <명령...> — 픽스처 준비. 실패하면 그 경우를 FAIL 로 세고 1 을 돌려준다.
    prep() {
        local label="$1"; shift
        if ! "$@" >/dev/null 2>"$ERRF"; then
            _record "$label (픽스처 준비: $*)" 0 "?" "$(cat "$ERRF")"
            return 1
        fi
    }

    # check_gate <레이블> <기대 종료코드> <stderr 부분문자열|-> -- <mkapp 인자...>
    # 이 스크립트 자신을 새 프로세스로 불러 실제 CLI 경로를 잰다. stdout 은 게이트 실패에서
    # 비어 있어야 한다.
    check_gate() {
        local label="$1" exp_rc="$2" needle="$3"; shift 3
        [ "${1:-}" = "--" ] && shift
        local rc ok=1 out err
        bash "$SELF" "$@" >"$OUTF" 2>"$ERRF"; rc=$?
        out="$(cat "$OUTF")"; err="$(cat "$ERRF")"
        [ "$rc" -ne "$exp_rc" ] && ok=0
        [ "$exp_rc" -ne 0 ] && [ -n "$out" ] && ok=0
        if [ "$needle" != "-" ]; then
            case "$err" in *"$needle"*) : ;; *) ok=0 ;; esac
        fi
        _record "$label" "$ok" "$rc" "$err"
    }

    # mkfixture <이름> <LSUIElement> <KeepAlive> — 서명 전 번들을 만들고 경로를 돌려준다.
    mkfixture() {
        local a="$FIX/$1/$APP_NAME.app"
        mkdir -p "$a/Contents/MacOS" "$a/Contents/Library/LaunchAgents"
        cp "$HELLO" "$a/Contents/MacOS/$APP_EXE"
        cp "$HELLO" "$a/Contents/MacOS/$CLI_EXE"
        write_info_plist "$a/Contents/Info.plist" "$2" "0.0.0"
        write_agent_plist "$a/Contents/Library/LaunchAgents/$BUNDLE_ID.plist" "$3"
        printf '%s' "$a"
    }

    # adhoc_sign <번들> — 안쪽 CLI 부터 ad-hoc + hardened runtime 으로 서명한다.
    adhoc_sign() {
        codesign --force --options runtime --sign - "$1/Contents/MacOS/$CLI_EXE" \
            && codesign --force --options runtime --sign - "$1"
    }

    # ── 신원 없이 도는 경우 ──
    app="$(mkfixture positive true dict)"
    if prep "positive" adhoc_sign "$app"; then
        check_gate "positive/ad-hoc + runtime 번들이 통과" 0 - -- --check "$app" --allow-adhoc
        "$app/Contents/MacOS/$APP_EXE"; rc=$?
        [ "$rc" -eq 0 ] && _record "positive/서명된 실행 파일이 실행됨" 1 "$rc" "" \
            || _record "positive/서명된 실행 파일이 실행됨" 0 "$rc" ""
    fi

    # 링커가 붙인 ad-hoc 서명까지 벗겨야 「서명 없는 산출물」이다.
    app="$(mkfixture unsigned true dict)"
    if prep "unsigned" codesign --remove-signature "$app/Contents/MacOS/$APP_EXE" \
        && prep "unsigned" codesign --remove-signature "$app/Contents/MacOS/$CLI_EXE"; then
        check_gate "unsigned/서명 없는 산출물" 1 "[서명 없음 또는 무효]" -- --check "$app" --allow-adhoc
    fi

    app="$(mkfixture ent-kag true dict)"
    if prep "ent-kag" codesign --force --options runtime --sign - "$app/Contents/MacOS/$CLI_EXE" \
        && prep "ent-kag" codesign --force --options runtime --sign - --entitlements "$ENT_KAG" "$app"; then
        check_gate "entitlement/keychain-access-groups" 1 "[entitlement 존재: keychain-access-groups] — $app" \
            -- --check "$app" --allow-adhoc
    fi

    app="$(mkfixture ent-sandbox true dict)"
    if prep "ent-sandbox" codesign --force --options runtime --sign - "$app/Contents/MacOS/$CLI_EXE" \
        && prep "ent-sandbox" codesign --force --options runtime --sign - --entitlements "$ENT_SBX" "$app"; then
        check_gate "entitlement/app-sandbox" 1 "[entitlement 존재: com.apple.security.app-sandbox]" \
            -- --check "$app" --allow-adhoc
    fi

    # 번들은 깨끗하고 안쪽 실행 파일에만 entitlement — 게이트가 안쪽까지 심문하는지.
    app="$(mkfixture ent-inner true dict)"
    if prep "ent-inner" codesign --force --options runtime --sign - --entitlements "$ENT_KAG" "$app/Contents/MacOS/$CLI_EXE" \
        && prep "ent-inner" codesign --force --options runtime --sign - "$app"; then
        check_gate "entitlement/안쪽 실행 파일에만" 1 \
            "[entitlement 존재: keychain-access-groups] — $app/Contents/MacOS/$CLI_EXE" \
            -- --check "$app" --allow-adhoc
    fi

    app="$(mkfixture lsui-absent absent dict)"
    if prep "lsui-absent" adhoc_sign "$app"; then
        check_gate "accessory/LSUIElement 없음" 1 "[액세서리 선언 누락]" -- --check "$app" --allow-adhoc
    fi

    app="$(mkfixture lsui-false false dict)"
    if prep "lsui-false" adhoc_sign "$app"; then
        check_gate "accessory/LSUIElement false" 1 "[액세서리 선언 누락]" -- --check "$app" --allow-adhoc
    fi

    app="$(mkfixture lsui-string string dict)"
    if prep "lsui-string" adhoc_sign "$app"; then
        check_gate "accessory/LSUIElement 문자열" 1 "[액세서리 선언 누락]" -- --check "$app" --allow-adhoc
    fi

    app="$(mkfixture no-runtime true dict)"
    if prep "no-runtime" codesign --force --sign - "$app/Contents/MacOS/$CLI_EXE" \
        && prep "no-runtime" codesign --force --sign - "$app"; then
        check_gate "runtime/hardened runtime 없음" 1 "[hardened runtime 없음]" -- --check "$app" --allow-adhoc
    fi

    app="$(mkfixture tampered true dict)"
    if prep "tampered" adhoc_sign "$app" \
        && prep "tampered" plutil -replace CFBundleVersion -string 9.9.9 "$app/Contents/Info.plist"; then
        check_gate "signature/서명 뒤 Info.plist 변조" 1 "[서명 없음 또는 무효]" -- --check "$app" --allow-adhoc
    fi

    app="$(mkfixture keepalive-true true true)"
    if prep "keepalive-true" adhoc_sign "$app"; then
        check_gate "agent/KeepAlive true" 1 "[LaunchAgent 형태 위반]" -- --check "$app" --allow-adhoc
    fi

    app="$(mkfixture strict-adhoc true dict)"
    if prep "strict-adhoc" adhoc_sign "$app"; then
        check_gate "strict/ad-hoc 은 개발 신원이 아님" 1 "[개발 신원 아님]" -- --check "$app"
    fi

    check_gate "structure/번들 없음" 1 "[번들 구조 누락]" -- --check "$FIX/nonexistent/$APP_NAME.app" --allow-adhoc
    check_gate "usage/모르는 인자" 2 - -- --bogus
    check_gate "usage/--allow-adhoc 은 --check 전용" 2 - -- --allow-adhoc --skip-build
    check_gate "usage/--check 에 경로 없음" 2 - -- --check

    # ── 옵트인하고 신원이 있을 때만 도는 경우 ──
    # 개발 신원 서명은 키체인 개인 키를 쓰고 타임스탬프 서버에 접속하므로 가드의 기본 동작으로 두지
    # 않는다. 잠긴 키체인이나 네트워크 불통에서 가드가 실패하고, 키 ACL 에 따라 키체인 프롬프트가
    # 무인 실행을 막을 수 있다. 서명 없는 산출물·entitlement·액세서리 선언 변이는 위의 ad-hoc 경우가
    # 덮는다.
    if [ "${CC_LANE_SELF_CHECK_IDENTITY:-}" != 1 ]; then
        echo "SKIP: CC_LANE_SELF_CHECK_IDENTITY=1 옵트인이 없어 개발 신원 서명 2건(엄격 통과·타임스탬프 없음)을 건너뜁니다 — 키체인 개인 키와 타임스탬프 서버를 쓰는 경우입니다"
        SKIP=$((SKIP + 2))
    elif ! resolve_identity; then
        echo "SKIP: 서명 신원을 정하지 못해 개발 신원 서명 2건(엄격 통과·타임스탬프 없음)을 건너뜁니다 — $IDENTITY_REASON"
        SKIP=$((SKIP + 2))
    elif identity="$IDENTITY"; identity_available "$identity"; then
        app="$(mkfixture identity-ts true dict)"
        if prep "identity-ts" codesign --force --options runtime --timestamp --sign "$identity" "$app/Contents/MacOS/$CLI_EXE" \
            && prep "identity-ts" codesign --force --options runtime --timestamp --sign "$identity" "$app"; then
            check_gate "identity/개발 신원 + runtime + 타임스탬프가 엄격 통과" 0 - -- --check "$app"
            "$app/Contents/MacOS/$APP_EXE"; rc=$?
            [ "$rc" -eq 0 ] && _record "identity/개발 신원 서명 실행 파일이 실행됨" 1 "$rc" "" \
                || _record "identity/개발 신원 서명 실행 파일이 실행됨" 0 "$rc" ""
        fi

        app="$(mkfixture identity-nots true dict)"
        if prep "identity-nots" codesign --force --options runtime --timestamp=none --sign "$identity" "$app/Contents/MacOS/$CLI_EXE" \
            && prep "identity-nots" codesign --force --options runtime --timestamp=none --sign "$identity" "$app"; then
            check_gate "identity/--timestamp=none 은 엄격 실패" 1 "[타임스탬프 없음]" -- --check "$app"
        fi
    else
        echo "SKIP: 서명 신원 '$identity' 이 키체인에 없어 개발 신원 서명 2건(엄격 통과·타임스탬프 없음)을 건너뜁니다"
        SKIP=$((SKIP + 2))
    fi

    echo "mkapp self-check: PASS=$PASS FAILS=$FAILS SKIP=$SKIP"
    [ "$FAILS" -eq 0 ]
}

# ── 인자 ────────────────────────────────────────────────────────────────────

MODE=build
OUT_DIR="$ROOT/.build/app"
IDENTITY_ARG=""
SKIP_BUILD=0
CHECK_APP=""
ALLOW_ADHOC=0
OUT_SET=0
INSTALL=0
REGISTER=0
INSTALL_DIR_ARG=""
INSTALL_DIR_SET=0
BIN_DIR_ARG=""
BIN_DIR_SET=0
LAUNCH_AGENTS_DIR_ARG=""
LAUNCH_AGENTS_DIR_SET=0
INSTALL_DIR=""
BIN_DIR=""
LAUNCH_AGENTS_DIR=""

while [ $# -gt 0 ]; do
    case "$1" in
        --out)
            [ $# -ge 2 ] && [ -n "$2" ] || usage_fail "--out 에 디렉터리가 필요합니다"
            OUT_DIR="$2"; OUT_SET=1; shift 2 ;;
        --identity)
            [ $# -ge 2 ] && [ -n "$2" ] || usage_fail "--identity 에 신원 이름이 필요합니다"
            IDENTITY_ARG="$2"; shift 2 ;;
        --skip-build)
            SKIP_BUILD=1; shift ;;
        --check)
            [ $# -ge 2 ] && [ -n "$2" ] || usage_fail "--check 에 번들 경로가 필요합니다"
            MODE=check; CHECK_APP="$2"; shift 2 ;;
        --allow-adhoc)
            ALLOW_ADHOC=1; shift ;;
        --self-check)
            MODE=self; shift ;;
        --install)
            INSTALL=1; shift ;;
        --register-login-item)
            REGISTER=1; shift ;;
        --check-installed)
            shift ;;
        --install-dir)
            [ $# -ge 2 ] && [ -n "$2" ] || usage_fail "--install-dir 에 디렉터리가 필요합니다"
            INSTALL_DIR_ARG="$2"; INSTALL_DIR_SET=1; shift 2 ;;
        --bin-dir)
            [ $# -ge 2 ] && [ -n "$2" ] || usage_fail "--bin-dir 에 디렉터리가 필요합니다"
            BIN_DIR_ARG="$2"; BIN_DIR_SET=1; shift 2 ;;
        --launch-agents-dir)
            [ $# -ge 2 ] && [ -n "$2" ] || usage_fail "--launch-agents-dir 에 디렉터리가 필요합니다"
            LAUNCH_AGENTS_DIR_ARG="$2"; LAUNCH_AGENTS_DIR_SET=1; shift 2 ;;
        *)
            usage_fail "모르는 인자: $1" ;;
    esac
done

# 새 두 모드의 조합 규칙. 기존 여섯 옵션의 단독 동작과 기존 조합은 아래 마지막 분기를 지나 그대로다.
if [ "$PROBE" -eq 1 ]; then
    if [ "$OUT_SET" -eq 1 ] || [ -n "$IDENTITY_ARG" ] || [ "$SKIP_BUILD" -eq 1 ] || [ "$MODE" != build ] \
        || [ "$ALLOW_ADHOC" -eq 1 ] || [ "$INSTALL" -eq 1 ] || [ "$REGISTER" -eq 1 ]; then
        usage_fail "--check-installed 는 --install-dir·--bin-dir·--launch-agents-dir 와만 씁니다"
    fi
    MODE=probe
elif [ "$INSTALL" -eq 1 ] || [ "$REGISTER" -eq 1 ]; then
    [ "$INSTALL" -eq 1 ] && [ "$REGISTER" -eq 1 ] \
        || usage_fail "--install 과 --register-login-item 은 함께만 씁니다"
    if [ "$SKIP_BUILD" -eq 1 ] || [ "$MODE" != build ] || [ "$ALLOW_ADHOC" -eq 1 ] \
        || [ "$LAUNCH_AGENTS_DIR_SET" -eq 1 ]; then
        usage_fail "적용 모드는 --identity·--out·--install-dir·--bin-dir 만 받습니다"
    fi
    MODE=apply
elif [ "$INSTALL_DIR_SET" -eq 1 ] || [ "$BIN_DIR_SET" -eq 1 ]; then
    usage_fail "--install-dir·--bin-dir 는 --check-installed 또는 --install --register-login-item 과 함께만 씁니다"
elif [ "$LAUNCH_AGENTS_DIR_SET" -eq 1 ]; then
    usage_fail "--launch-agents-dir 는 --check-installed 와 함께만 씁니다"
fi

[ "$ALLOW_ADHOC" -eq 1 ] && [ "$MODE" != check ] && usage_fail "--allow-adhoc 은 --check 와 함께만 씁니다"

IDENTITY=""
IDENTITY_REASON=""

case "$MODE" in
    probe)
        resolve_install_paths
        probe_installed ;;
    apply)
        resolve_install_paths
        case "${CC_APPLY_CHECK:-}" in
            "") install_and_register ;;
            kickoff|pre-apply) apply_check ;;
            *) usage_fail "CC_APPLY_CHECK 는 kickoff 또는 pre-apply 만 받습니다: $CC_APPLY_CHECK" ;;
        esac ;;
    build)
        require_identity
        build_app "$OUT_DIR" "$IDENTITY" "$SKIP_BUILD" ;;
    check)
        if gate_bundle "$CHECK_APP" $((1 - ALLOW_ADHOC)); then
            echo "mkapp: 게이트 통과 — $CHECK_APP"
        else
            echo "mkapp: 게이트 실패 — 위반 $VIOLATIONS 건: $CHECK_APP" >&2
            exit 1
        fi ;;
    self)
        run_self_check ;;
esac
