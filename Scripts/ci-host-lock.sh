#!/bin/bash
# 맥에 고정한 CI 잡이 쓰는 호스트 전역 읽기-쓰기 잠금과, 모든 CI 잡이 쓰는 테스트 상한 `limit`.
#
# 같은 macOS 계정으로 도는 셀프호스트 러너 여러 대가 한 호스트의 시간·프로세스 표·사용자 키체인
# 검색 목록을 함께 쓴다. 맥에 고정한 잡은 판정이 그 상태에 기대는 구간을 배타 잠금(EX)으로, 빌드와
# 가해 부하만 있는 구간을 공유 잠금(SH)으로 묶어, 잠금을 쓰는 잡끼리 한 잡의 판정 구간이 다른 잡의
# 실질 스텝과 겹치지 않게 한다. 러너를 레포 변수로 고르는 잡은 잠금을 쓰지 않으므로, 그 잡을 맥으로
# 되돌린 동안에는 이 격리가 보장되지 않는다.
# 러너가 한 대면 큐에 자기 항목만 있어 모든 획득이 곧바로 성공한다.
#
# 하위 명령:
#   acquire <sh|ex> <job> <budget-min>  잠금을 잡는다. 보유자 프로세스를 띄우고 그것이 잠금을
#                                       받을 때까지 기다린다. budget-min 은 그 잡의 작업 상한(분)이다.
#   release                             이 잡의 보유자를 끝내고 결과를 보고한다(잡의 마지막 스텝).
#   limit <초> -- [이름=값 …] <명령…>    명령을 자식으로 띄워 같은 혼잡 보정 시계로 잰다. 과금 시간이
#                                       <초> 에 이르거나 벽시계가 보유 한도에 이르면 자식 트리를
#                                       TERM → 10초 → KILL 로 끝내고 124 로 끝난다. 그 밖에는 자식의
#                                       종료 코드(신호로 죽었으면 128+신호 번호)를 돌려준다. 잠금이
#                                       없어도 동작한다. `이름=값` 은 exec 직전에 환경에 넣는다.
#   hold <sh|ex> <job>                  내부용 — 보유자 진입점. 아래 perl 본문이 실행한다.
#
# 잠금은 스텝을 넘어 살아 있어야 하므로 스텝 셸이 아니라 백그라운드 보유자 프로세스가 쥔다.
# 보유자는 이 파일 아래쪽의 perl 본문이고(`perl -x`), 도착 순서 큐로 입장하며, 기록한
# `Runner.Worker` 가 사라지면 놓고, 작업 상한이나 보유 한도에 이르면 그 잡의 스텝 프로세스를
# 끝내고 놓는다.
#
# 혼잡 보정 시계: 작업 상한은 잠금을 쥔 동안의 과금 시간으로 잰다. 보유자는 틱마다 1분 부하와
# 코어 수를 읽고, 부하가 코어 수보다 크면 Worker 자손 가운데 실행 가능(`ps` 상태 `R`)한 것의 수 K 와
# 그 틱에 받은 CPU 초를 잰다. 그 틱의 과금은 경과 × min(1, 받은 CPU ÷ (경과 × min(K, 코어 수)))
# 이다. 한가한 틱, 실행 가능한 자손이 없는 틱, 앞 틱의 기준이 없는 틱, 표본을 읽지 못한 틱,
# Worker 를 모르는 보유자는 경과를 그대로 과금한다. 그래서 잠들어 멈춘 잡은 혼잡 중에도 벽시계로
# 끊기고, 혼잡으로 CPU 를 받지 못한 잡은 받은 CPU 만큼만 과금된다. 잠금을 쥔 벽시계의 합이 보유
# 한도 H 에 이르면 과금과 상관없이 끝낸다.
#
# 환경:
#   CC_LANE_HOST_LOCK_DIR        호스트 잠금 디렉터리(기본 $HOME/.cc-lane-ci/host-lock, 모드 700)
#   CC_LANE_HOST_LOCK_STATE_DIR  잡별 상태 디렉터리(기본 $RUNNER_TEMP/ci-host-lock)
#   CC_LANE_HOST_LOCK_WORKER_PID      시험 전용 — 「<pid> <시작 시각>」 가짜 Worker
#   CC_LANE_HOST_LOCK_BUDGET_SECONDS  시험 전용 — 초 단위 작업 상한
#   CC_LANE_HOST_LOCK_SAMPLER         시험 전용 — 틱마다 인자 없이 실행해 `sysctl`·`ps` 대신 쓰는
#                                     표본 실행체. 출력 첫 줄은 「<1분 부하> <코어 수>」, 이어서
#                                     「pid ppid state time command」 줄들이다.
#   CC_LANE_HOST_LOCK_TICK_SECONDS    시험 전용 — 틱 길이(기본 15초)
#   CC_LANE_HOST_LOCK_HOLD_SECONDS    시험 전용 — 보유 한도와 `limit` 의 벽시계 한도(기본 H)
#   시험 전용 변수는 CC_LANE_HOST_LOCK_DIR 가 기본값이 아닐 때만 읽는다. 기본 잠금을 쓰는
#   실제 잡에서 이 변수가 우연히 설정돼도 남의 잡을 겨누거나 상한을 바꾸지 않게 하기 위해서다.
#
# 종료 코드: 0=획득·해제 성공(보유자 소실·홈브루 perl 부재·Worker 미확인은 경고만 내고 0)
#            1=획득 실패, 대기 상한 W 초과, 또는 해제 시 작업 상한·보유 한도 도달 보고
#            2=사용법 오류
set -u

# `ps -o lstart=` 의 문면을 보유자와 앞단이 같은 로캘로 읽어야 pid 재사용 확인이 맞는다.
export LC_ALL=C

# 보유 한도 H(분)와 이 기기의 러너 수. 한 잡이 잠금을 쥐는 벽시계는 H 를 넘지 않으므로, 한 번의
# 잠금 대기 상한은 W = (러너 수 − 1) × H 다. 작업 상한은 과금 시간에 걸리므로 W 와 무관하다.
# 맥에 고정한 잡의 `timeout-minutes` 는 훅 대기 여유 1440분 + H + W × 잠금 요청 수다. 훅 대기 여유는
# 러너의 잡 시작 훅이 체크아웃 전에 기기의 큐에서 기다리는 시간의 몫이다. 이 두 값을 바꾸면 그런
# 잡의 `timeout-minutes` 를 같은 변경에서 다시 계산한다. 시험이 이 두 줄을 읽어 그 산술을 대조한다.
H_MINUTES=720
RUNNERS=4
W_MINUTES=$(((RUNNERS - 1) * H_MINUTES))
W_SECONDS=$((W_MINUTES * 60))
POLL=0.1

DEFAULT_LOCK_DIR="$HOME/.cc-lane-ci/host-lock"
LOCK_DIR="${CC_LANE_HOST_LOCK_DIR:-$DEFAULT_LOCK_DIR}"
STATE_DIR="${CC_LANE_HOST_LOCK_STATE_DIR:-${RUNNER_TEMP:+$RUNNER_TEMP/ci-host-lock}}"
TEST_MODE=0
[ "$LOCK_DIR" = "$DEFAULT_LOCK_DIR" ] || TEST_MODE=1
SELF="${BASH_SOURCE[0]}"

# 보유자와 `limit` 의 perl 본문은 이 세 값을 환경에서 읽는다. 실제 잡에서는 지워 기본값으로 돈다.
if [ "$TEST_MODE" = 0 ]; then
    unset CC_LANE_HOST_LOCK_SAMPLER CC_LANE_HOST_LOCK_TICK_SECONDS CC_LANE_HOST_LOCK_HOLD_SECONDS
fi
HOLD_SECONDS="${CC_LANE_HOST_LOCK_HOLD_SECONDS:-$((H_MINUTES * 60))}"

# 홈브루 perl 을 **절대 경로로** 쓴다. 러너의 잡 종료 고아 정리는 환경 변수로 대상을 찾는데,
# `/usr/bin/perl` 실행체의 환경은 그 경로로 보이지 않아 보유자가 정리에서 빠진다. 러너 PATH 에서
# 맨 `perl` 은 `/usr/bin/perl` 로 풀리므로 이름으로 부르면 안 된다. 없으면 플랫폼 perl 로 돌고
# 경고만 낸다 — 두 perl 모두 커널 flock 을 그대로 쓰고, 잃는 것은 안전망 하나다.
if [ -x /opt/homebrew/bin/perl ]; then
    PERL=/opt/homebrew/bin/perl
    PERL_FALLBACK=0
else
    PERL=/usr/bin/perl
    PERL_FALLBACK=1
fi

fail_acquire() {
    echo "::error::host-lock 획득 실패 — $*"
    exit 1
}

state_get() {
    [ -f "$STATE_DIR/state" ] || return 0
    sed -n "s/^$1=//p" "$STATE_DIR/state" | tail -n 1
}

# 상태 파일은 보유자가 살아 있는 동안 보유자만 쓴다. 앞단은 보유자를 띄우기 전과 끝낸 뒤에만
# 쓰므로 두 쓰기가 겹치지 않는다. 쓰기는 임시 파일에서 이름 바꾸기로 한다.
state_set() {
    local f="$STATE_DIR/state" tmp="$STATE_DIR/state.tmp-$$"
    {
        [ -f "$f" ] && grep -v "^$1=" "$f"
        printf '%s=%s\n' "$1" "$2"
    } > "$tmp" && mv -f "$tmp" "$f"
}

# 다른 프로세스가 띄운 보유자는 pid 가 재사용될 수 있으므로 argv 로 확인한다.
holder_alive() {
    [ -n "${1:-}" ] || return 1
    ps -o command= -p "$1" 2>/dev/null | grep -q 'ci-host-lock\.sh hold '
}

# 이 프로세스가 방금 띄운 자식은 좀비가 될 수 있어 `kill -0` 만으로는 끝남을 모른다.
child_alive() {
    local st
    st="$(ps -o stat= -p "$1" 2>/dev/null | tr -d ' ')"
    [ -n "$st" ] && [ "${st#Z}" = "$st" ]
}

wait_gone() {
    local pid="$1" limit="$2" i=0
    while holder_alive "$pid"; do
        if [ "$i" -ge "$limit" ]; then
            kill -KILL "$pid" 2>/dev/null
            return 1
        fi
        sleep "$POLL"
        i=$((i + 1))
    done
    return 0
}

holder_list() {
    ps -A -o pid=,command= \
        | sed -nE 's/^ *([0-9]+) .*ci-host-lock\.sh hold (sh|ex) ([^ ]+).*/\3\/\1(\2)/p' \
        | tr '\n' ' '
}

norm_ws() {
    tr -s ' \t' '  ' | sed 's/^ //; s/ $//'
}

# 스텝 셸은 `Runner.Worker` 가 직접 띄운다. 그래서 `$$` 에서 위로 올라가면 `comm` 이
# `Runner.Worker` 로 끝나는 조상이 나온다. 보유자는 곧 분리돼 PPID 가 1 이 되므로 여기서
# 한 번 찾아 기록하고, 보유자는 그 pid 만 확인한다.
find_worker() {
    local p=$$ line comm i=0
    while [ -n "$p" ] && [ "$p" -gt 1 ] && [ "$i" -lt 64 ]; do
        line="$(ps -o ppid=,comm= -p "$p" 2>/dev/null)" || return 1
        [ -n "$line" ] || return 1
        comm="$(printf '%s' "$line" | sed -E 's/^ *[0-9]+ +//')"
        case "$comm" in
            *Runner.Worker) echo "$p"; return 0 ;;
        esac
        p="$(printf '%s' "$line" | awk '{print $1}')"
        i=$((i + 1))
    done
    return 1
}

first_acquire() {
    local wpid="" wstart="" override=0
    if [ "$SELF" != "$STATE_DIR/ci-host-lock.sh" ]; then
        # 이후의 모든 acquire·release·보유자는 이 사본을 실행한다. 작업 트리가 다른 커밋으로
        # 바뀌는 잡(api-surface-guard 의 베이스 덤프)에서도 같은 장치가 돌게 하기 위해서다.
        if ! cp "$SELF" "$STATE_DIR/ci-host-lock.sh" || ! chmod 755 "$STATE_DIR/ci-host-lock.sh"; then
            fail_acquire "스크립트 사본을 $STATE_DIR 에 만들지 못했다"
        fi
    fi
    if [ "$TEST_MODE" = 1 ] && [ -n "${CC_LANE_HOST_LOCK_WORKER_PID:-}" ]; then
        wpid="${CC_LANE_HOST_LOCK_WORKER_PID%% *}"
        wstart="$(printf '%s' "${CC_LANE_HOST_LOCK_WORKER_PID#* }" | norm_ws)"
        override=1
    else
        wpid="$(find_worker)" || wpid=""
        if [ -n "$wpid" ]; then
            wstart="$(ps -o lstart= -p "$wpid" 2>/dev/null | norm_ws)"
        fi
    fi
    if [ -z "$wpid" ] || [ -z "$wstart" ]; then
        echo "::warning::host-lock Runner.Worker 조상 미확인 — 감시 없이 진행"
        wpid=""
        wstart=""
    fi
    if [ "$PERL_FALLBACK" = 1 ]; then
        echo "::warning::host-lock 보유자가 러너 잡 종료 정리 밖에 있습니다 — /opt/homebrew/bin/perl 없음"
    fi
    state_set worker_pid "$wpid" || fail_acquire "상태 파일을 쓰지 못했다"
    state_set worker_start "$wstart"
    state_set worker_override "$override"
    # 작업 상한은 잠금을 쥔 동안의 과금 시간으로만 잰다. 러너의 작업 시작 훅이 호스트 큐에서 기다린
    # 시간, 체크아웃, 잠금 대기는 과금하지 않는다. 보유자는 이 네 값을 이어받아 틱마다 늘리고,
    # SH 에서 EX 로 바꿀 때 새 보유자가 다시 이어받는다.
    state_set charged 0
    state_set held_wall 0
    state_set asleep 0
    state_set load_max 0
}

cmd_acquire() {
    local mode="${1:-}" job="${2:-}" budget="${3:-}" budget_s old hp s waited_from
    case "$mode" in
        sh|ex) ;;
        *) fail_acquire "모드 '$mode' 는 sh 나 ex 여야 한다" ;;
    esac
    [ -n "$job" ] || fail_acquire "잡 이름이 비었다"
    case "$budget" in
        ''|*[!0-9]*) fail_acquire "작업 상한 '$budget' 이 분 단위 정수가 아니다" ;;
    esac
    [ -n "$STATE_DIR" ] || fail_acquire "CC_LANE_HOST_LOCK_STATE_DIR 와 RUNNER_TEMP 가 모두 비었다"
    if ! (umask 077 && mkdir -p "$LOCK_DIR/queue") || ! chmod 700 "$LOCK_DIR"; then
        fail_acquire "잠금 디렉터리 $LOCK_DIR 를 만들지 못했다"
    fi
    mkdir -p "$STATE_DIR" || fail_acquire "상태 디렉터리 $STATE_DIR 를 만들지 못했다"

    budget_s=$((budget * 60))
    if [ "$TEST_MODE" = 1 ] && [ -n "${CC_LANE_HOST_LOCK_BUDGET_SECONDS:-}" ]; then
        budget_s="$CC_LANE_HOST_LOCK_BUDGET_SECONDS"
    fi

    [ -f "$STATE_DIR/state" ] || first_acquire

    # SH → EX: 이 잡의 SH 보유자가 끝난 것을 확인한 뒤에야 새 보유자를 큐 끝에 세운다.
    # 보유자는 끝날 때 상태 파일 전체를 다시 쓰므로, 앞단의 상태 쓰기는 그 뒤에 한다.
    old="$(cat "$STATE_DIR/holder.pid" 2>/dev/null || true)"
    if holder_alive "$old"; then
        s="$(state_get status)"
        kill -TERM "$old" 2>/dev/null
        wait_gone "$old" 300 || state_set lost holder
        if [ "$mode" = ex ] && [ "$s" = "held sh" ]; then
            echo "::notice::host-lock sh released (→ex)"
        fi
    elif [ -n "$old" ]; then
        case "$(state_get status)" in
            held*|waiting*) state_set lost holder ;;
        esac
    fi

    state_set budget_seconds "$budget_s" || fail_acquire "상태 파일을 쓰지 못했다"
    state_set budget_min "$budget"
    state_set status spawned
    export CC_LANE_HOST_LOCK_DIR="$LOCK_DIR" CC_LANE_HOST_LOCK_STATE_DIR="$STATE_DIR"
    # 스텝의 stdout·stderr 를 물려받지 않는다 — 물려받으면 러너가 파이프가 닫히기를 기다려
    # 스텝이 늦게 끝나고, 명령 치환은 보유자가 끝날 때까지 돌아오지 않는다.
    CC_LANE_HOST_LOCK_HOLD_SECONDS="$HOLD_SECONDS" \
        "$PERL" -x "$STATE_DIR/ci-host-lock.sh" hold "$mode" "$job" \
        </dev/null >>"$STATE_DIR/holder.log" 2>&1 &
    hp=$!
    echo "$hp" > "$STATE_DIR/holder.pid" || fail_acquire "보유자 pid 를 기록하지 못했다"

    waited_from="$(date +%s)"
    while :; do
        s="$(state_get status)"
        case "$s" in
            "held $mode")
                echo "::notice::host-lock $mode acquired (waited $(state_get waited)s)"
                exit 0
                ;;
            error*)
                fail_acquire "${s#error }"
                ;;
        esac
        if ! child_alive "$hp"; then
            [ "$(state_get status)" = "held $mode" ] && continue
            fail_acquire "보유자가 잠금을 받기 전에 끝났다 — $(tail -n 1 "$STATE_DIR/holder.log" 2>/dev/null)"
        fi
        if [ $(($(date +%s) - waited_from)) -gt "$W_SECONDS" ]; then
            echo "::error::host-lock 대기 상한 W(${W_MINUTES}분) 초과 — 보유자 $(holder_list)"
            kill -TERM "$hp" 2>/dev/null
            exit 1
        fi
        sleep "$POLL"
    done
}

# 취소된 스텝의 자손은 러너가 신호하지 않아 고아로 남을 수 있다. 잠금을 놓기 전에, 이 잡의
# `RUNNER_TRACKING_ID` 를 환경에 가진 프로세스를 작업 상한과 같은 TERM → 10초 → KILL 로 끝낸다.
# 자신과 그 조상(해제 스텝 셸), 그리고 보유자는 뺀다. 환경이 `ps -E` 로 보이지 않는 실행체와
# 명시 환경으로 뜬 자식은 이 방법으로 찾을 수 없다.
reap_job_orphans() {
    [ -n "${RUNNER_TRACKING_ID:-}" ] || return 0
    local keep p tree pids live="" pid i=0
    tree="$(ps -A -o pid=,ppid=)"
    keep=" $$ "
    p=$$
    while [ -n "$p" ] && [ "$p" -gt 1 ]; do
        p="$(printf '%s\n' "$tree" | awk -v c="$p" '$1 == c { print $2; exit }')"
        [ -n "$p" ] && keep="$keep$p "
    done
    # `pgrep` 은 환경을 보지 않는다.
    # shellcheck disable=SC2009
    pids="$(ps -E -ww -A -o pid=,command= \
        | grep -v 'ci-host-lock\.sh hold ' \
        | awk -v id="RUNNER_TRACKING_ID=$RUNNER_TRACKING_ID" \
            '{ for (i = 2; i <= NF; i++) if ($i == id) { print $1; break } }')"
    for pid in $pids; do
        case "$keep" in *" $pid "*) continue ;; esac
        # 목록을 뜬 `ps`·`awk` 같은 이 프로세스의 짧은 자식은 이미 끝났다.
        kill -0 "$pid" 2>/dev/null && live="$live $pid"
    done
    [ -n "$live" ] || return 0
    echo "host-lock: 이 잡의 남은 프로세스를 끝낸다:"
    for pid in $live; do
        ps -o pid=,ppid=,command= -p "$pid" 2>/dev/null || true
    done
    # shellcheck disable=SC2086
    kill -TERM $live 2>/dev/null
    while [ "$i" -lt 100 ]; do
        p=""
        for pid in $live; do
            kill -0 "$pid" 2>/dev/null && p="$p $pid"
        done
        live="$p"
        [ -n "$live" ] || return 0
        sleep "$POLL"
        i=$((i + 1))
    done
    # shellcheck disable=SC2086
    kill -KILL $live 2>/dev/null
    return 0
}

cmd_release() {
    local hp died=0
    if [ -z "$STATE_DIR" ] || [ ! -f "$STATE_DIR/state" ]; then
        echo "::notice::host-lock released"
        exit 0
    fi
    reap_job_orphans
    hp="$(cat "$STATE_DIR/holder.pid" 2>/dev/null || true)"
    if holder_alive "$hp"; then
        # 대기 중이면 큐 항목을 지우고, 보유 중이면 놓고 끝난다. 작업 상한 처리 중인 보유자는
        # 자손 종료를 마친 뒤 끝난다.
        kill -TERM "$hp" 2>/dev/null
        wait_gone "$hp" 300 || true
    elif [ -n "$hp" ]; then
        case "$(state_get status)" in
            held*|waiting*) died=1 ;;
        esac
    fi
    if [ -n "$(state_get capped)" ]; then
        if [ "$(state_get capped_by)" = hold ]; then
            echo "::error::host-lock 보유 한도 ${H_MINUTES}분 도달 — 스텝 프로세스를 종료했다"
        else
            echo "::error::host-lock 작업 상한 $(state_get budget_min)분 도달 — 스텝 프로세스를 종료했다"
        fi
        echo "::notice::$(clock_summary)"
        exit 1
    fi
    if [ -n "$(state_get lost)" ] || [ "$died" = 1 ]; then
        echo "::warning::host-lock 보유자 소실 — 이 창의 배타성 미보장"
        exit 0
    fi
    echo "::notice::host-lock released"
    # 혼잡 몫을 뺀 잡만 시계의 수치를 더 적는다.
    if awk -v c="$(state_get charged)" -v w="$(state_get held_wall)" 'BEGIN { exit !(c + 0 < w + 0) }'; then
        echo "::notice::$(clock_summary)"
    fi
    exit 0
}

# 보유자가 상태 파일에 남긴 시계의 수치를 분 단위로 한 줄에 적는다.
clock_summary() {
    awk -v w="$(state_get held_wall)" -v c="$(state_get charged)" \
        -v s="$(state_get asleep)" -v l="$(state_get load_max)" \
        'BEGIN { printf "host-lock 보유 %.1f분 · 과금 %.1f분 · 잠든 시간 %.1f분 · 최대 부하 %.2f", w / 60, c / 60, s / 60, l }'
}

usage() {
    echo "사용법: $0 acquire <sh|ex> <job> <budget-min> | release | limit <초> -- [이름=값 …] <명령…>" >&2
    exit 2
}

cmd_limit() {
    case "${1:-}" in
        ''|*[!0-9]*|0) usage ;;
    esac
    [ "${2:-}" = "--" ] || usage
    [ $# -ge 3 ] || usage
    CC_LANE_HOST_LOCK_HOLD_SECONDS="$HOLD_SECONDS" exec "$PERL" -x "$SELF" limit "$@"
}

case "${1:-}" in
    acquire) shift; cmd_acquire "$@" ;;
    release) cmd_release ;;
    limit) shift; cmd_limit "$@" ;;
    hold) shift; CC_LANE_HOST_LOCK_HOLD_SECONDS="$HOLD_SECONDS" exec "$PERL" -x "$SELF" hold "$@" ;;
    *) usage ;;
esac
exit 0

# 아래는 보유자와 `limit` 의 본문이다. bash 는 위의 `exit` 에서 멈추고, `perl -x` 는 다음 `#!perl`
# 줄부터 읽는다.
# shellcheck disable=SC2317
: <<'__HOLDER__'
#!perl
use strict;
use warnings;
use Fcntl qw(:flock);
use POSIX qw(WNOHANG);
use Time::HiRes qw(time sleep);

# 보유자는 exec 없는 fork 를 하지 않는다. fork 된 자식은 보유자가 죽은 뒤에도 잠금 fd 를 쥐고
# 있지만 exec 된 자식은 쥐지 않는다(`$^F` = 2 라 잠금 fd 는 exec 에서 닫힌다). 그래서 자식은
# 파이프로 곧바로 exec 하는 `ps`·`sysctl`(시험에서는 표본 실행체)뿐이고, 잠금 fd 는 보유자가
# 시작한 뒤에 연다.
my $POLL = 0.1;
# 표본 하나(`sysctl` 과 `ps` 를 합쳐)의 기한. 멈춘 `ps` 하나가 감시 루프를 세우지 않게 한다.
my $SAMPLE_LIMIT = 10;
my $TICK = positive($ENV{CC_LANE_HOST_LOCK_TICK_SECONDS}) // 15;
my $HOLD_LIMIT = positive($ENV{CC_LANE_HOST_LOCK_HOLD_SECONDS}) // 43200;
my $SAMPLER = $ENV{CC_LANE_HOST_LOCK_SAMPLER};
$SAMPLER = undef if defined $SAMPLER && $SAMPLER eq '';

# 보유자에서는 TERM 을 받았는지, `limit` 에서는 받은 신호의 이름이다.
my $term = 0;

# 무시된 SIGCHLD 는 exec 를 넘어 물려받는다. 그 상태에서는 자식을 거둘 수 없어 표본과 `limit`
# 의 종료 코드를 읽지 못한다.
$SIG{CHLD} = 'DEFAULT';

sub positive {
    my ($v) = @_;
    return undef unless defined $v && $v =~ /\A\d+(?:\.\d+)?\z/ && $v > 0;
    return $v;
}

# ── 혼잡 보정 시계 ──

# 명령을 띄워 표준 출력을 모은다. 기한을 넘기거나 신호를 받으면 그 자식에 KILL 을 보내고 실패로 본다.
sub capture {
    my ($deadline, @cmd) = @_;
    my $pid = open(my $fh, '-|');
    return undef unless defined $pid;
    if (!$pid) {
        no warnings 'exec';
        exec { $cmd[0] } @cmd;
        POSIX::_exit(127);
    }
    my ($buf, $rin) = ('', '');
    vec($rin, fileno($fh), 1) = 1;
    while (1) {
        my $left = $deadline - time;
        if ($term || $left <= 0) {
            kill 'KILL', $pid;
            close $fh;
            return undef;
        }
        my $n = select(my $rout = $rin, undef, undef, $left);
        next if $n <= 0;
        my $r = sysread $fh, $buf, 65536, length $buf;
        next if !defined $r && $!{EINTR};
        if (!defined $r) {
            kill 'KILL', $pid;
            close $fh;
            return undef;
        }
        last if $r == 0;
    }
    close $fh;
    return $? == 0 ? $buf : undef;
}

# `ps` 의 `time`(`[[dd-]hh:]mm:ss.cc`)을 초로 바꾼다.
sub cpu_seconds {
    my ($t) = @_;
    my $days = 0;
    $days = $1 if $t =~ s/\A(\d+)-//;
    return undef unless $t =~ /\A[\d:.]+\z/;
    my $s = 0;
    $s = $s * 60 + $_ for split /:/, $t;
    return $s + $days * 86400;
}

# 1분 부하와 코어 수를 읽고, 부하가 코어 수보다 크고 행이 필요하면 프로세스 표를 함께 읽는다.
# 실패하면 undef 다. 출력의 첫 수가 1분 부하, 마지막 수가 코어 수다.
sub sample {
    my ($want_rows) = @_;
    my $deadline = time + $SAMPLE_LIMIT;
    my ($head, @lines);
    if (defined $SAMPLER) {
        my $out = capture($deadline, $SAMPLER);
        return undef unless defined $out;
        ($head, @lines) = split /\n/, $out;
    } else {
        $head = capture($deadline, '/usr/sbin/sysctl', '-n', 'vm.loadavg', 'hw.activecpu');
    }
    return undef unless defined $head;
    my @n = $head =~ /(\d+(?:\.\d+)?)/g;
    return undef if @n < 2 || $n[-1] <= 0;
    my %s = (load => $n[0], cpus => $n[-1]);
    return \%s unless $want_rows && $s{load} > $s{cpus};
    if (!defined $SAMPLER) {
        my $out = capture($deadline, '/bin/ps', '-A', '-o', 'pid=,ppid=,state=,time=,command=');
        return undef unless defined $out;
        @lines = split /\n/, $out;
    }
    my @rows;
    for my $l (@lines) {
        next unless $l =~ /\A\s*(\d+)\s+(\d+)\s+(\S+)\s+(\S+)\s?(.*)\z/;
        my $t = cpu_seconds($4);
        push @rows, [$1, $2, $3, $t, $5] if defined $t;
    }
    $s{rows} = \@rows;
    return \%s;
}

# 잴 자손: 기준 pid 의 자손(`limit` 은 기준 pid 자신도). 보유자와 `limit`, 그리고 그 둘이 표본을
# 뜨려고 띄운 `ps`·`sysctl` 은 뺀다. 돌려주는 것은 pid 별 CPU 초와 실행 가능한 수다.
sub measured {
    my ($rows, $root, $with_root) = @_;
    my (%kids, %row, %tool);
    for my $r (@$rows) {
        push @{ $kids{ $r->[1] } }, $r->[0];
        $row{ $r->[0] } = $r;
        $tool{ $r->[0] } = 1 if $r->[4] =~ /ci-host-lock\.sh (?:hold|limit) /;
    }
    my (%cpu, %seen);
    my $k = 0;
    my @todo = $with_root ? ($root) : @{ $kids{$root} || [] };
    while (defined(my $p = shift @todo)) {
        next if $seen{$p}++;
        my $r = $row{$p} or next;
        push @todo, @{ $kids{$p} || [] };
        next if $p == $$ || $tool{$p};
        next if $tool{ $r->[1] } && $r->[4] =~ m{\A(?:/bin/ps|/usr/sbin/sysctl)(?:\s|\z)};
        $cpu{$p} = $r->[3];
        $k++ if $r->[2] =~ /\AR/;
    }
    return (\%cpu, $k);
}

# 한 틱을 과금한다. 기준 pid 가 없으면(Worker 를 모르는 보유자) 경과를 그대로 과금한다.
# 앞 틱의 기준은 바로 앞 틱이 붐빈 틱일 때만 남는다.
sub tick {
    my ($c, $root, $with_root) = @_;
    my $s = sample(defined $root);
    my $now = time;
    my $dt = $now - $c->{last};
    $dt = 0 if $dt < 0;
    $c->{last} = $now;
    my $rate = 1;
    my $base = $c->{prev};
    $c->{prev} = undef;
    if ($s) {
        $c->{load_max} = $s->{load} if $s->{load} > $c->{load_max};
        if ($s->{rows}) {
            my ($cpu, $k) = measured($s->{rows}, $root, $with_root);
            $c->{prev} = $cpu;
            if ($k == 0) {
                $c->{asleep} += $dt;
            } elsif ($base && $dt > 0) {
                my $got = 0;
                for my $p (keys %$cpu) {
                    my $d = $cpu->{$p} - ($base->{$p} // 0);
                    $got += $d if $d > 0;
                }
                my $n = $k < $s->{cpus} ? $k : $s->{cpus};
                $rate = $got / ($dt * $n);
                $rate = 1 if $rate > 1;
            }
        }
    }
    $c->{held_wall} += $dt;
    $c->{charged} += $dt * $rate;
}

sub new_clock {
    my (%from) = @_;
    my %c = (last => time, prev => undef);
    for my $k (qw(charged held_wall asleep load_max)) {
        my $v = $from{$k};
        $c{$k} = defined $v && $v =~ /\A\d+(?:\.\d+)?\z/ ? $v : 0;
    }
    return \%c;
}

run_limit() if @ARGV && $ARGV[0] eq 'limit';

# ── 보유자 ──

my ($cmd, $mode, $job) = @ARGV;
die "사용법: hold <sh|ex> <job>\n"
    unless defined $cmd && $cmd eq 'hold' && defined $mode && $mode =~ /\A(?:sh|ex)\z/ && defined $job;
my $lockdir = $ENV{CC_LANE_HOST_LOCK_DIR} or die "CC_LANE_HOST_LOCK_DIR 가 없다\n";
my $statedir = $ENV{CC_LANE_HOST_LOCK_STATE_DIR} or die "CC_LANE_HOST_LOCK_STATE_DIR 가 없다\n";
my $statefile = "$statedir/state";

$SIG{TERM} = sub { $term = 1 };
$SIG{HUP} = 'IGNORE';

my %st;
if (open my $fh, '<', $statefile) {
    while (my $l = <$fh>) {
        chomp $l;
        $st{$1} = $2 if $l =~ /\A([a-z_]+)=(.*)\z/;
    }
    close $fh;
}

sub write_state {
    my $tmp = "$statefile.tmp-$$";
    open my $fh, '>', $tmp or return 0;
    print {$fh} "$_=$st{$_}\n" for sort keys %st;
    close $fh or return 0;
    return rename $tmp, $statefile;
}

sub fail {
    $st{status} = "error $_[0]";
    write_state();
    exit 2;
}

# ── 도착: gate.lock 아래에서 순번을 받고, 잠근 큐 항목을 이름 바꾸기로 세운다 ──
open my $gate, '>>', "$lockdir/gate.lock" or fail("gate.lock 을 열지 못했다: $!");
flock($gate, LOCK_EX) or fail("gate.lock flock 실패: $!");
my $seq = 0;
if (open my $s, '<', "$lockdir/seq") {
    my $l = <$s>;
    $seq = $1 if defined $l && $l =~ /\A(\d+)/;
    close $s;
}
$seq++;
{
    my $tmp = "$lockdir/seq.tmp-$$";
    open my $s, '>', $tmp or fail("seq 를 쓰지 못했다: $!");
    print {$s} "$seq\n";
    close $s or fail("seq 를 쓰지 못했다: $!");
    rename $tmp, "$lockdir/seq" or fail("seq 를 바꾸지 못했다: $!");
}
my $qtmp = "$lockdir/queue/.tmp-$$";
open my $qfh, '>', $qtmp or fail("큐 항목을 만들지 못했다: $!");
flock($qfh, LOCK_EX | LOCK_NB) or fail("큐 항목 flock 실패: $!");
my $qname = sprintf '%012d-%d-%s', $seq, $$, $mode;
my $qpath = "$lockdir/queue/$qname";
rename $qtmp, $qpath or fail("큐 항목 이름을 바꾸지 못했다: $!");
flock($gate, LOCK_UN);
close $gate;
my $arrive = time;

$st{status} = "waiting $mode";
$st{holder_pid} = $$;
write_state() or fail("상태 파일을 쓰지 못했다: $!");

my $main;
sub open_main {
    open $main, '>>', "$lockdir/main.lock" or fail("main.lock 을 열지 못했다: $!");
}
sub same_inode {
    my @a = stat $main;
    my @b = stat "$lockdir/main.lock";
    return @a && @b && $a[0] == $b[0] && $a[1] == $b[1];
}
sub worker_gone {
    my $w = $st{worker_pid};
    return 0 unless defined $w && $w ne '';
    return !kill(0, $w);
}

# 더 오래된 살아 있는 항목이 있는지 본다. 주인이 살아 있는 항목에는 다른 프로세스가 배타 flock 을
# 걸 수 없다. 걸리면 주인이 죽은 것이므로 그 항목을 거둔다.
sub older_alive {
    my ($any, $ex) = (0, 0);
    opendir my $d, "$lockdir/queue" or fail("큐 디렉터리를 읽지 못했다: $!");
    for my $e (readdir $d) {
        next unless $e =~ /\A(\d+)-\d+-(sh|ex)\z/;
        next unless $1 < $seq;
        my $m = $2;
        my $p = "$lockdir/queue/$e";
        open my $fh, '<', $p or next;
        if (flock($fh, LOCK_EX | LOCK_NB)) {
            unlink $p;
            close $fh;
            next;
        }
        close $fh;
        $any = 1;
        $ex = 1 if $m eq 'ex';
    }
    closedir $d;
    return ($any, $ex);
}

open_main();
while (1) {
    if ($term || worker_gone()) {
        unlink $qpath;
        $st{status} = $term ? 'released' : 'worker-gone';
        write_state();
        exit 0;
    }
    my ($any, $ex) = older_alive();
    my $ok = $mode eq 'ex'
        ? (!$any && flock($main, LOCK_EX | LOCK_NB))
        : (!$ex && flock($main, LOCK_SH | LOCK_NB));
    if ($ok) {
        last if same_inode();
        # 잡은 fd 가 가리키는 파일이 이미 경로에서 바뀌었다 — 다시 연다.
        flock($main, LOCK_UN);
        close $main;
        open_main();
        next;
    }
    sleep $POLL;
}
unlink $qpath;
close $qfh;

$st{waited} = sprintf '%.1f', time - $arrive;
# 작업 상한과 보유 한도는 잠금을 쥔 동안만 잰다. 잠금 대기는 과금하지 않는다. 앞선 보유자(SH 에서
# EX 로 바꾸기 전)가 남긴 값을 이어받는다.
my $clock = new_clock(%st);
my $budget = $st{budget_seconds} || 0;
save_clock();
$st{status} = "held $mode";
write_state() or fail("상태 파일을 쓰지 못했다: $!");

sub save_clock {
    $st{$_} = sprintf '%.3f', $clock->{$_} for qw(charged held_wall asleep);
    $st{load_max} = sprintf '%.2f', $clock->{load_max};
}

# 상태를 먼저 적고 잠금을 놓는다 — `held` 가 보이는 동안은 실제로 쥐고 있다. 마지막 틱 뒤의
# 조각은 벽시계 그대로 과금한다.
sub finish {
    my $now = time;
    my $dt = $now - $clock->{last};
    if ($dt > 0) {
        $clock->{held_wall} += $dt;
        $clock->{charged} += $dt;
        $clock->{last} = $now;
    }
    save_clock();
    $st{status} = $_[0] // 'released';
    write_state();
    flock($main, LOCK_UN);
    exit 0;
}

sub ps_field {
    my ($pid, $field) = @_;
    open my $p, '-|', '/bin/ps', '-o', "$field=", '-p', $pid or return undef;
    my $v = do { local $/; <$p> };
    close $p;
    return undef unless defined $v;
    $v =~ s/\s+/ /g;
    $v =~ s/\A //;
    $v =~ s/ \z//;
    return $v eq '' ? undef : $v;
}

# Worker 의 자손 가운데 자신과 이 잡의 다른 보유자를 뺀 프로세스.
sub victims {
    my ($w) = @_;
    open my $p, '-|', '/bin/ps', '-A', '-o', 'pid=,ppid=,command=' or return ();
    my (%kids, %holder);
    while (my $l = <$p>) {
        next unless $l =~ /\A\s*(\d+)\s+(\d+)\s(.*)\z/s;
        push @{ $kids{$2} }, $1;
        $holder{$1} = 1 if $3 =~ /ci-host-lock\.sh hold /;
    }
    close $p;
    my @out;
    my @todo = @{ $kids{$w} || [] };
    my %seen;
    while (defined(my $c = shift @todo)) {
        next if $seen{$c}++;
        push @todo, @{ $kids{$c} || [] };
        next if $c == $$ || $holder{$c};
        push @out, $c;
    }
    return @out;
}

sub cap {
    my ($by) = @_;
    my $w = $st{worker_pid};
    # Worker 를 찾지 못한 잡에서는 끝낼 대상을 정할 수 없어 잠금만 놓는다.
    if (!defined $w || $w eq '') {
        $st{lost} = 'worker';
        finish();
    }
    my $start = ps_field($w, 'lstart');
    my $same = defined $start && $start eq ($st{worker_start} // '');
    if ($same && !$st{worker_override}) {
        my $comm = ps_field($w, 'comm');
        $same = defined $comm && $comm =~ /Runner\.Worker\z/;
    }
    # pid 가 재사용됐으면 남의 프로세스를 죽이지 않는다.
    if (!$same) {
        $st{lost} = 'worker';
        finish();
    }
    $st{capped} = int time;
    $st{capped_by} = $by;
    save_clock();
    write_state();
    my @v = victims($w);
    kill 'TERM', @v if @v;
    my $deadline = time + 10;
    while (@v && time < $deadline) {
        @v = grep { kill 0, $_ } @v;
        sleep $POLL if @v;
    }
    kill 'KILL', @v if @v;
    finish();
}

# 첫 표본은 첫 틱에 뜬다. 획득 직후의 보유자에게는 자식이 없다.
my $next_tick = $clock->{last} + $TICK;
while (1) {
    finish() if $term;
    finish('worker-gone') if worker_gone();
    if (!same_inode() && !$st{lost}) {
        # 보유 중에 잠금 파일이 지워지거나 바뀌었다. 배타성이 깨진 것을 알아챌 뿐 막지는 못한다.
        $st{lost} = 'inode';
        write_state();
    }
    if (time >= $next_tick) {
        my $w = $st{worker_pid};
        tick($clock, (defined $w && $w ne '') ? $w : undef, 0);
        $next_tick = $clock->{last} + $TICK;
        save_clock();
        write_state();
        finish() if $term;
        # 한 틱에 두 한도에 함께 이르면 작업 상한 도달로 적는다.
        if ($clock->{charged} >= $budget) {
            cap('budget');
        } elsif ($clock->{held_wall} >= $HOLD_LIMIT) {
            cap('hold');
        }
    }
    sleep $POLL;
}

# ── limit ──

sub status_code {
    my ($s) = @_;
    return 128 + ($s & 127) if $s & 127;
    return $s >> 8;
}

sub descendants {
    my ($root) = @_;
    open my $p, '-|', '/bin/ps', '-A', '-o', 'pid=,ppid=' or return ();
    my %kids;
    while (my $l = <$p>) {
        push @{ $kids{$2} }, $1 if $l =~ /\A\s*(\d+)\s+(\d+)/;
    }
    close $p;
    my (@out, %seen);
    my @todo = @{ $kids{$root} || [] };
    while (defined(my $c = shift @todo)) {
        next if $seen{$c}++;
        push @out, $c;
        push @todo, @{ $kids{$c} || [] };
    }
    return @out;
}

# 자식 트리에 신호를 보내고 10초 기다린 뒤 남은 것을 KILL 한다. 자식의 대기 상태를 돌려준다.
sub stop_tree {
    my ($pid, $sig) = @_;
    my @rest = descendants($pid);
    kill $sig, $pid, @rest;
    my $status;
    my $deadline = time + 10;
    while (1) {
        $status = $? if !defined $status && waitpid($pid, WNOHANG) == $pid;
        @rest = grep { kill 0, $_ } @rest;
        last if defined $status && !@rest;
        last if time >= $deadline;
        sleep $POLL;
    }
    if (!defined $status) {
        kill 'KILL', $pid, descendants($pid), @rest;
        waitpid($pid, 0);
        $status = $?;
    } elsif (@rest) {
        kill 'KILL', @rest;
    }
    return $status;
}

sub run_limit {
    my (undef, $limit, $dash, @rest) = @ARGV;
    my $usage = "사용법: limit <초> -- [이름=값 …] <명령…>\n";
    die $usage unless defined $limit && $limit =~ /\A[1-9]\d*\z/ && defined $dash && $dash eq '--';
    my %env;
    while (@rest && $rest[0] =~ /\A([A-Za-z_][A-Za-z0-9_]*)=(.*)\z/s) {
        $env{$1} = $2;
        shift @rest;
    }
    die $usage unless @rest;
    $SIG{$_} = sub { $term ||= $_[0] } for qw(TERM INT HUP);
    my $pid = fork;
    die "ci-host-lock limit: fork 실패: $!\n" unless defined $pid;
    if (!$pid) {
        $SIG{$_} = 'DEFAULT' for qw(TERM INT HUP);
        $ENV{$_} = $env{$_} for keys %env;
        no warnings 'exec';
        exec { $rest[0] } @rest;
        print STDERR "ci-host-lock limit: $rest[0] 를 실행하지 못했다: $!\n";
        POSIX::_exit(127);
    }
    my $c = new_clock();
    my $next = $c->{last} + $TICK;
    while (1) {
        exit status_code($?) if waitpid($pid, WNOHANG) == $pid;
        exit status_code(stop_tree($pid, $term)) if $term;
        if (time >= $next) {
            tick($c, $pid, 1);
            $next = $c->{last} + $TICK;
            next if $term;
            my $why = $c->{charged} >= $limit ? "과금 시간이 상한 ${limit}초에"
                : $c->{held_wall} >= $HOLD_LIMIT ? "벽시계가 보유 한도 ${HOLD_LIMIT}초에"
                : undef;
            if (defined $why) {
                printf STDERR "ci-host-lock limit: %s 이르러 명령을 끝낸다 — 벽시계 %.1f초 · 과금 %.1f초 · 잠든 시간 %.1f초 · 최대 부하 %.2f\n",
                    $why, $c->{held_wall}, $c->{charged}, $c->{asleep}, $c->{load_max};
                stop_tree($pid, 'TERM');
                exit 124;
            }
        }
        sleep $POLL;
    }
}
__END__
__HOLDER__
