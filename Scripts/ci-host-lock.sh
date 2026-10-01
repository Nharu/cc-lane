#!/bin/bash
# CI 잡 사이의 호스트 전역 읽기-쓰기 잠금.
#
# 같은 macOS 계정으로 도는 셀프호스트 러너 여러 대가 한 호스트의 시간·프로세스 표·사용자 키체인
# 검색 목록을 함께 쓴다. 판정이 그 상태에 기대는 구간은 배타 잠금(EX)으로, 빌드와 가해 부하만
# 있는 구간은 공유 잠금(SH)으로 묶어, 어떤 잡의 판정 구간도 다른 잡의 실질 스텝과 겹치지 않게 한다.
# 러너가 한 대면 큐에 자기 항목만 있어 모든 획득이 곧바로 성공한다.
#
# 하위 명령:
#   acquire <sh|ex> <job> <budget-min>  잠금을 잡는다. 보유자 프로세스를 띄우고 그것이 잠금을
#                                       받을 때까지 기다린다. budget-min 은 그 잡의 작업 상한(분)이다.
#   release                             이 잡의 보유자를 끝내고 결과를 보고한다(잡의 마지막 스텝).
#   hold <sh|ex> <job>                  내부용 — 보유자 진입점. 아래 perl 본문이 실행한다.
#
# 잠금은 스텝을 넘어 살아 있어야 하므로 스텝 셸이 아니라 백그라운드 보유자 프로세스가 쥔다.
# 보유자는 이 파일 아래쪽의 perl 본문이고(`perl -x`), 도착 순서 큐로 입장하며, 기록한
# `Runner.Worker` 가 사라지면 놓고, 작업 상한에 이르면 그 잡의 스텝 프로세스를 끝내고 놓는다.
#
# 환경:
#   CC_LANE_HOST_LOCK_DIR        호스트 잠금 디렉터리(기본 $HOME/.cc-lane-ci/host-lock, 모드 700)
#   CC_LANE_HOST_LOCK_STATE_DIR  잡별 상태 디렉터리(기본 $RUNNER_TEMP/ci-host-lock)
#   CC_LANE_HOST_LOCK_WORKER_PID      시험 전용 — 「<pid> <시작 시각>」 가짜 Worker
#   CC_LANE_HOST_LOCK_BUDGET_SECONDS  시험 전용 — 초 단위 작업 상한
#   시험 전용 두 변수는 CC_LANE_HOST_LOCK_DIR 가 기본값이 아닐 때만 읽는다. 기본 잠금을 쓰는
#   실제 잡에서 이 변수가 우연히 설정돼도 남의 잡을 겨누지 않게 하기 위해서다.
#
# 종료 코드: 0=획득·해제 성공(보유자 소실·홈브루 perl 부재·Worker 미확인은 경고만 내고 0)
#            1=획득 실패, 대기 상한 W 초과, 또는 해제 시 작업 상한 도달 보고
#            2=사용법 오류
set -u

# `ps -o lstart=` 의 문면을 보유자와 앞단이 같은 로캘로 읽어야 pid 재사용 확인이 맞는다.
export LC_ALL=C

# 대기 상한 W = (R_max − 1) × B_max = 3 × 40분. 러너 수나 어떤 잡의 작업 상한을 바꾸면 이 값과
# 두 워크플로의 `timeout-minutes` 를 같은 변경에서 다시 계산한다.
W_SECONDS=7200
POLL=0.1

DEFAULT_LOCK_DIR="$HOME/.cc-lane-ci/host-lock"
LOCK_DIR="${CC_LANE_HOST_LOCK_DIR:-$DEFAULT_LOCK_DIR}"
STATE_DIR="${CC_LANE_HOST_LOCK_STATE_DIR:-${RUNNER_TEMP:+$RUNNER_TEMP/ci-host-lock}}"
TEST_MODE=0
[ "$LOCK_DIR" = "$DEFAULT_LOCK_DIR" ] || TEST_MODE=1
SELF="${BASH_SOURCE[0]}"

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

# `ps -o etime=` 의 [[dd-]hh:]mm:ss 를 초로 바꾼다.
etime_seconds() {
    local e d=0 h=0 m=0 s=0 a b c
    e="$(printf '%s' "$1" | tr -d ' ')"
    case "$e" in
        *-*) d="${e%%-*}"; e="${e#*-}" ;;
    esac
    IFS=: read -r a b c <<EOF
$e
EOF
    if [ -n "$c" ]; then
        h="$a"; m="$b"; s="$c"
    else
        m="$a"; s="$b"
    fi
    echo $((10#$d * 86400 + 10#$h * 3600 + 10#$m * 60 + 10#$s))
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
    local wpid="" wstart="" override=0 jstart now el
    if [ "$SELF" != "$STATE_DIR/ci-host-lock.sh" ]; then
        # 이후의 모든 acquire·release·보유자는 이 사본을 실행한다. 작업 트리가 다른 커밋으로
        # 바뀌는 잡(api-surface-guard 의 베이스 덤프)에서도 같은 장치가 돌게 하기 위해서다.
        if ! cp "$SELF" "$STATE_DIR/ci-host-lock.sh" || ! chmod 755 "$STATE_DIR/ci-host-lock.sh"; then
            fail_acquire "스크립트 사본을 $STATE_DIR 에 만들지 못했다"
        fi
    fi
    now="$(date +%s)"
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
    if [ -n "$wpid" ] && el="$(ps -o etime= -p "$wpid" 2>/dev/null)" && [ -n "$el" ]; then
        jstart=$((now - $(etime_seconds "$el")))
    else
        echo "::warning::host-lock Runner.Worker 조상 미확인 — 감시 없이 진행"
        wpid=""
        wstart=""
        jstart="$now"
    fi
    if [ "$PERL_FALLBACK" = 1 ]; then
        echo "::warning::host-lock 보유자가 러너 잡 종료 정리 밖에 있습니다 — /opt/homebrew/bin/perl 없음"
    fi
    state_set worker_pid "$wpid" || fail_acquire "상태 파일을 쓰지 못했다"
    state_set worker_start "$wstart"
    state_set worker_override "$override"
    state_set job_start "$jstart"
    state_set wait_total 0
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
            echo "::error::host-lock 대기 상한 W(120분) 초과 — 보유자 $(holder_list)"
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
        echo "::error::host-lock 작업 상한 $(state_get budget_min)분 도달 — 스텝 프로세스를 종료했다"
        exit 1
    fi
    if [ -n "$(state_get lost)" ] || [ "$died" = 1 ]; then
        echo "::warning::host-lock 보유자 소실 — 이 창의 배타성 미보장"
        exit 0
    fi
    echo "::notice::host-lock released"
    exit 0
}

case "${1:-}" in
    acquire) shift; cmd_acquire "$@" ;;
    release) cmd_release ;;
    hold) shift; exec "$PERL" -x "$SELF" hold "$@" ;;
    *)
        echo "사용법: $0 acquire <sh|ex> <job> <budget-min> | release" >&2
        exit 2
        ;;
esac
exit 0

# 아래는 보유자 본문이다. bash 는 위의 `exit` 에서 멈추고, `perl -x` 는 다음 `#!perl` 줄부터 읽는다.
# shellcheck disable=SC2317
: <<'__HOLDER__'
#!perl
use strict;
use warnings;
use Fcntl qw(:flock);
use Time::HiRes qw(time sleep);

# 보유자는 exec 없는 fork 를 하지 않는다. fork 된 자식은 보유자가 죽은 뒤에도 잠금 fd 를 쥐고
# 있지만 exec 된 자식은 쥐지 않는다(`$^F` = 2 라 잠금 fd 는 exec 에서 닫힌다). 그래서 자식은
# 목록 형태 파이프로 바로 exec 하는 `ps` 뿐이고, 잠금 fd 는 보유자가 시작한 뒤에 연다.
my $POLL = 0.1;
my ($cmd, $mode, $job) = @ARGV;
die "사용법: hold <sh|ex> <job>\n"
    unless defined $cmd && $cmd eq 'hold' && defined $mode && $mode =~ /\A(?:sh|ex)\z/ && defined $job;
my $lockdir = $ENV{CC_LANE_HOST_LOCK_DIR} or die "CC_LANE_HOST_LOCK_DIR 가 없다\n";
my $statedir = $ENV{CC_LANE_HOST_LOCK_STATE_DIR} or die "CC_LANE_HOST_LOCK_STATE_DIR 가 없다\n";
my $statefile = "$statedir/state";

my $term = 0;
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

my $now = time;
my $waited = $now - $arrive;
$st{wait_total} = sprintf '%.3f', ($st{wait_total} || 0) + $waited;
$st{waited} = sprintf '%.1f', $waited;
# 작업 상한은 잡 시작부터의 작업 시간에 걸고 잠금 대기는 뺀다.
my $cap_at = ($st{job_start} || int $now) + ($st{budget_seconds} || 0) + $st{wait_total};
$st{cap_at} = int $cap_at;
$st{status} = "held $mode";
write_state() or fail("상태 파일을 쓰지 못했다: $!");

# 상태를 먼저 적고 잠금을 놓는다 — `held` 가 보이는 동안은 실제로 쥐고 있다.
sub finish {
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

while (1) {
    finish() if $term;
    finish('worker-gone') if worker_gone();
    if (!same_inode() && !$st{lost}) {
        # 보유 중에 잠금 파일이 지워지거나 바뀌었다. 배타성이 깨진 것을 알아챌 뿐 막지는 못한다.
        $st{lost} = 'inode';
        write_state();
    }
    cap() if time >= $cap_at;
    sleep $POLL;
}
__END__
__HOLDER__
