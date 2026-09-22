#!/bin/bash
# EngineGuards source scanner — read-only by construction. Fail-closed everywhere:
# exit 0 ONLY on a clean scan of >=1 file.
set -u
MODE=engine
if [ "${1:-}" = "--tests" ]; then MODE=tests; shift; fi   # 테스트 모드: 패턴 1-3만 (4·5·6 제외)
if [ "$#" -eq 0 ]; then                       # 빈 argv = 배선 실패, 조용한 통과 금지
    echo "error: EngineGuards scanned 0 files — failing closed" >&2
    exit 2
fi
awk -v mode="$MODE" '
  function report(msg) { printf "%s:%d:%d: error: %s\n", FILENAME, FNR, RSTART, msg > "/dev/stderr"; hit=1 }
  # 6b 의 면제가 재는 잔여를 만든다 — 안전 형태를 **길이를 보존하며** 공백으로 덮는다.
  # 지우지 않고 덮는 이유는 RSTART 가 원본 줄의 칸이어야 진단이 위반한 그 출현을 가리키기
  # 때문이다. 한 줄에 안전 형태와 위반이 함께 있으면 안전 형태만 덮이고 위반이 남는다.
  # 덮기는 문자를 지우기만 하므로 덮기가 없던 위반을 새로 만들 수는 없다.
  function maskSafeProcessInfo(line,   out, rest, pad, i) {
    out = ""; rest = line
    while (match(rest, /ProcessInfo[ \t]*\.[ \t]*processInfo[ \t]*\.[ \t]*(processIdentifier|processName|processorCount|activeProcessorCount|physicalMemory|systemUptime|hostName|globallyUniqueString|operatingSystemVersion|operatingSystemVersionString|thermalState|isLowPowerModeEnabled)([^A-Za-z0-9_]|$)/)) {
      pad = ""
      for (i = 0; i < RLENGTH; i++) pad = pad " "
      out = out substr(rest, 1, RSTART - 1) pad
      rest = substr(rest, RSTART + RLENGTH)
    }
    return out rest
  }
  # 패턴 1-3 (자격증명 파괴; 엔진·테스트 공통)
  match($0, /NSHomeDirectory|homeDirectoryForCurrentUser|expandingTildeInPath|NSSearchPathForDirectoriesInDomains|getpw(uid|nam)|URL\.(home|applicationSupport|library|documents|desktop|downloads|user)Directory|\.urls?\(for:[ \t]*\.(home|applicationSupport|library|documents|desktop|downloads|user)Directory/) {
    report("home-directory API ignores $HOME and returns the real /Users; inject the root via EngineEnv (prod root = ProcessInfo.environment[\"HOME\"])") }
  match($0, /kSecUseDataProtectionKeychain/) {
    report("kSecUseDataProtectionKeychain targets a store claude never reads (silent corruption); use the default file-based keychain") }
  match($0, /(^|[^A-Za-z0-9_])backups\//) {
    report("backups/ is frozen legacy territory; build the engine vault backups path via vaultRoot.appendingPathComponent(\"backups\")") }
  # 패턴 4·5 (엔진 전용; 테스트 모드에서 제외 — ccSwapGeneration은 테스트 합법, UI-링크는 엔진 헤드리스 불변식)
  mode == "engine" && FILENAME !~ /\/Sources\/CCLaneKit\/Generation\/LegacyGenerationProbe\.swift$/ && match($0, /ccSwapGeneration/) {
    report("ccSwapGeneration is ceded to legacy; the engine writes ccSwapLaneGeneration. The one legal READ belongs only in Generation/LegacyGenerationProbe.swift") }
  mode == "engine" && match($0, /import[ \t]+((class|struct|enum|protocol|func|var|let|typealias)[ \t]+)?(AppKit|SwiftUI|Cocoa)([^A-Za-z0-9_]|$)/) {
    report("the engine (CCLaneKit) must not link AppKit/SwiftUI/Cocoa — the headless differential-testing invariant; UI belongs in CCLaneApp, not the engine") }
  # 패턴 6 (엔진 전용; 테스트 모드에서 제외 — 테스트 타깃은 환경변수를 정당하게 읽는다)
  #
  # 6a. C 환경 접근자. 자기 루트를 환경에서 꺼내는 C 경로이고 정당한 용례가 없다.
  #     `environ` 자체는 넣지 않는다 — posix_spawn 에 자식의 환경으로 넘기는 정당한 용례가
  #     실재하며(t1 의 프로세스 그룹 스포너), 특정 변수를 읽으려면 결국 getenv 를 거쳐야 한다.
  mode == "engine" && match($0, /(getenv|setenv|putenv|unsetenv)([^A-Za-z0-9_]|$)/) {
    report("the engine must not read the process environment through the C accessors; take the roots by injection as EngineEnv") }
  # 6b. ProcessInfo 인스턴스 획득. `.environment` 와의 인접을 요구하던 앞 판본은 네 형태로
  #     빠져나갔다 — 2단 별칭(let pi = ProcessInfo.processInfo 다음 줄의 pi.environment),
  #     ProcessInfo() 직접 초기화, 그리고 줄바꿈으로 나눈 체이닝(줄 단위 스캐너가 원리적으로
  #     볼 수 없다). 그래서 인접이 아니라 **인스턴스를 얻는 것 자체**를 금지하고, 그 자리에서
  #     안전한 멤버로 곧장 소비하는 형태만 면제한다. 별칭은 안전 멤버로 끝나지 않으므로 별칭이
  #     만들어지는 줄에서 걸리고, 그래서 다음 줄의 .environment 를 볼 필요가 없다.
  #     면제 목록이 값역을 좁히는 방향이라 새 멤버는 기본이 금지다 — 넓히려면 여기 적어야 한다.
  #
  #     **면제는 줄이 아니라 출현 단위다.** 「이 줄 어딘가에 안전 멤버 이름이 있는가」로 재던
  #     앞 판본은 위반과 안전 이름을 같은 줄에 적기만 하면 위반을 통째로 면제했고, 통과하는
  #     형태에 우회 의도가 필요 없었다 — 한 줄에 두 선언, 후행 주석 하나, 호스트명과 홈 경로를
  #     함께 찍는 로그 한 줄이 전부 통과했다. 지금은 안전 형태를 덮은 잔여에서 찾으므로
  #     「이 줄의 출현이 **전부** 안전 소비인가」를 잰다.
  #     덮기가 길이를 보존하므로 RSTART 는 여전히 원본 줄의 칸이고, 첫 출현이 아니라 면제되지
  #     않은 첫 출현을 가리킨다 — 진단 칸이 위반한 그 자리를 짚는다.
  mode == "engine" && match(maskSafeProcessInfo($0), /ProcessInfo/) {
    report("the engine must not resolve its own root from the process environment; take the roots by injection as EngineEnv. Only the executable composition root reads the environment") }
  END { exit hit ? 10 : 0 }
' "$@"
rc=$?
[ "$rc" -eq 0 ]  && exit 0     # clean scan of >=1 file
[ "$rc" -eq 10 ] && exit 1     # banned pattern(s) -> block build
echo "EngineGuards: scanner malfunction (awk exit $rc); failing closed" >&2
exit 1                         # any other awk exit -> block, never pass silently
