#!/bin/bash
# CC Lane.app 조립 + 서명 + 서명 후 산출물 게이트.
#
# SwiftPM 은 .app 을 조립하지 않으므로 번들 레이아웃·Info.plist·LaunchAgent plist·codesign 은
# 이 스크립트가 소유한다. 게이트는 의도가 아니라 결과를 지킨다 — 서명이 끝난 산출물을 심문하므로
# entitlement 가 어떤 경로로 들어왔든(파일, 떠도는 플래그, 툴체인 변경) 잡는다. 설치·로그인 항목
# 등록·노터라이즈는 하지 않는다.
#
# 사용법:
#   Scripts/mkapp.sh [--out DIR] [--identity NAME] [--skip-build]
#       release 빌드 → DIR/CC Lane.app 조립 → 서명 → 엄격 게이트. DIR 기본값은 .build/app.
#   Scripts/mkapp.sh --check APP [--allow-adhoc]
#       이미 있는 번들에 게이트만 적용한다(쓰기 없음). --allow-adhoc 은 개발 신원·타임스탬프
#       판정만 건너뛴다 — 자기 점검의 양성 대조군 전용이다.
#   Scripts/mkapp.sh --self-check
#       게이트 판별력 자기 점검. 위반을 심은 픽스처를 임시 디렉터리에 만들어 각각이 옳은 이유로
#       실패하는지 단언한다. 기본은 ad-hoc 서명만 쓰며, 개발 신원으로 서명하는 경우는
#       CC_LANE_SELF_CHECK_IDENTITY=1 일 때만 돌고(키체인 개인 키와 Apple 타임스탬프 서버를 쓴다)
#       그 밖에는 사유를 인쇄하고 SKIP 한다.
#
# 서명 신원: --identity > CC_LANE_SIGN_IDENTITY > 기본 개발 신원.
#
# 종료 코드: 0=통과 / 1=게이트 위반 또는 자기 점검 실패 / 2=사용법·배선 실패 / 3=서명 신원 부재.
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
DEFAULT_IDENTITY="Apple Development: Jae Hyun Lee (LDR64SH4N5)"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/cc-mkapp.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

usage_fail() {
    echo "mkapp: $1" >&2
    echo "mkapp: 사용법: mkapp.sh [--out DIR] [--identity NAME] [--skip-build] | --check APP [--allow-adhoc] | --self-check" >&2
    exit 2
}

wiring_fail() {
    echo "mkapp: $1" >&2
    exit 2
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
    security find-identity -v -p codesigning 2>/dev/null | grep -Fq -e "\"$1\"" -e " $1 "
}

# ── 조립 ────────────────────────────────────────────────────────────────────

build_app() {
    local out_dir="$1" identity="$2" skip_build="$3"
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
    write_agent_plist "$app/Contents/Library/LaunchAgents/$BUNDLE_ID.plist" dict
    plutil -lint -s "$app/Contents/Info.plist" "$app/Contents/Library/LaunchAgents/$BUNDLE_ID.plist" \
        || wiring_fail "plist 검사 실패"

    # 안쪽부터 서명한다. entitlement 인자는 어떤 경로로도 넘기지 않고 --deep 서명도 쓰지 않는다.
    codesign --force --options runtime --timestamp --sign "$identity" "$app/Contents/MacOS/$CLI_EXE" >&2 \
        || { echo "mkapp: 서명 실패: $app/Contents/MacOS/$CLI_EXE" >&2; exit 1; }
    codesign --force --options runtime --timestamp --sign "$identity" "$app" >&2 \
        || { echo "mkapp: 서명 실패: $app" >&2; exit 1; }

    if ! gate_bundle "$app" 1; then
        echo "mkapp: 게이트 실패 — 위반 $VIOLATIONS 건: $app" >&2
        exit 1
    fi
    echo "mkapp: 서명·게이트 통과 $version — $app"
}

# ── 자기 점검 ───────────────────────────────────────────────────────────────

run_self_check() {
    local identity="$1"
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
		<string>SSHKTP82GD.cc-lane</string>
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
    elif identity_available "$identity"; then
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

while [ $# -gt 0 ]; do
    case "$1" in
        --out)
            [ $# -ge 2 ] && [ -n "$2" ] || usage_fail "--out 에 디렉터리가 필요합니다"
            OUT_DIR="$2"; shift 2 ;;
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
        *)
            usage_fail "모르는 인자: $1" ;;
    esac
done

[ "$ALLOW_ADHOC" -eq 1 ] && [ "$MODE" != check ] && usage_fail "--allow-adhoc 은 --check 와 함께만 씁니다"

IDENTITY="${IDENTITY_ARG:-${CC_LANE_SIGN_IDENTITY:-$DEFAULT_IDENTITY}}"

case "$MODE" in
    build)
        build_app "$OUT_DIR" "$IDENTITY" "$SKIP_BUILD" ;;
    check)
        if gate_bundle "$CHECK_APP" $((1 - ALLOW_ADHOC)); then
            echo "mkapp: 게이트 통과 — $CHECK_APP"
        else
            echo "mkapp: 게이트 실패 — 위반 $VIOLATIONS 건: $CHECK_APP" >&2
            exit 1
        fi ;;
    self)
        run_self_check "$IDENTITY" ;;
esac
