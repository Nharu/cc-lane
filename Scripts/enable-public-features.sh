#!/bin/bash
# 공개 기능 세 가지(auto-swap·auto-lending·profile-check)를 위험 고지에 동의한 채로 켠다.
#
# 사용법:
#   Scripts/enable-public-features.sh
#
# 순서:
#   1. 설치 프로브(`Scripts/mkapp.sh --check-installed`)가 0 이 아니면 그 종료 코드로 끝낸다 — 설치가
#      수렴하지 않은 상태에서는 아무 기능도 켜지 않는다.
#   2. 설치된 CLI 로 `feature enable <id> --accept-risk` 를 세 기능에 차례로 부른다. 동의를 이미 기록했거나
#      이미 켜져 있어도 같은 결과다.
#   3. `feature status` 출력이 세 줄 `auto-swap: 켜짐`·`auto-lending: 켜짐`·`profile-check: 켜짐` 과 줄 전체로
#      일치할 때만 0, 아니면 1 로 끝낸다.
#
# 설치된 CLI 는 계정 데이터베이스(dscl)의 홈 아래 `.local/bin/cc-lane` 이다(mkapp.sh 와 같은 방법).
# 시험은 프로브를 CC_LANE_INSTALL_PROBE(셸 명령 문자열)로, CLI 를 CC_LANE_CLI(실행 파일 경로)로 바꿔 끼운다.
#
# 종료 코드: 0=세 기능 모두 켜짐 / 1=켜기 실패 또는 상태 불일치 / 그 밖=설치 프로브의 종료 코드.
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"

FEATURES=(auto-swap auto-lending profile-check)

account_home() {
    local home
    home="$(dscl . -read "/Users/$(id -un)" NFSHomeDirectory 2>/dev/null \
        | sed -e 's/^NFSHomeDirectory:[[:space:]]*//' -e 's/^[[:space:]]*//' | sed -n '/./{p;q;}')"
    case "$home" in
        /*) printf '%s\n' "$home" ;;
        *) return 1 ;;
    esac
}

fail() {
    echo "enable-public-features: $1" >&2
    exit 1
}

# 1. 설치 프로브.
probe="${CC_LANE_INSTALL_PROBE:-bash \"$HERE/mkapp.sh\" --check-installed}"
eval "$probe"
rc=$?
if [ "$rc" -ne 0 ]; then
    echo "enable-public-features: 설치 프로브가 수렴을 확인하지 못했습니다(종료 $rc) — Scripts/mkapp.sh --install --register-login-item 으로 먼저 설치하십시오" >&2
    exit "$rc"
fi

# 2. 세 기능 켜기.
if [ -n "${CC_LANE_CLI:-}" ]; then
    cli="$CC_LANE_CLI"
else
    home="$(account_home)" || fail "계정 데이터베이스에서 홈 디렉터리를 읽지 못했습니다"
    cli="$home/.local/bin/cc-lane"
fi
[ -x "$cli" ] || fail "설치된 CLI 를 실행할 수 없습니다: $cli"

for feature in "${FEATURES[@]}"; do
    "$cli" feature enable "$feature" --accept-risk || fail "기능을 켜지 못했습니다: $feature"
done

# 3. 상태 확인.
status="$("$cli" feature status)" || fail "기능 상태를 읽지 못했습니다"
expected="$(printf '%s: 켜짐\n' "${FEATURES[@]}")"
if [ "$status" != "$expected" ]; then
    echo "enable-public-features: 세 기능이 모두 켜지지 않았습니다:" >&2
    printf '%s\n' "$status" >&2
    exit 1
fi
echo "enable-public-features: 세 기능이 모두 켜졌습니다"
exit 0
