[English](README.md) | 한국어

# cc-lane

## 소개

cc-lane 은 한 사람이 가진 여러 Claude Code 설정 디렉터리(계정)를 macOS 메뉴 막대에서 관리하는 비공식 로컬 도구입니다. 메뉴 막대 앱과 `cc-lane` 명령줄 도구로 이루어져 있습니다.

앱 화면은 한국어로만 제공됩니다.

## 요구 환경

- macOS 14 이상
- Swift 6 툴체인(Xcode)
- 키체인에 있는 유효한 코드 서명 신원(`Apple Development:` 개발 신원). 설치 스크립트가 이 신원으로 앱을 서명합니다.
- Claude Code
- 사용량 표시를 쓰려면 별도 서드파티 앱 Claude Usage Tracker

## 설치

```sh
git clone https://github.com/Nharu/cc-lane.git
cd cc-lane
bash Scripts/mkapp.sh --install --register-login-item
```

앱을 빌드·서명해 `/Applications/cc-lane.app` 에 설치하고, 로그인 항목으로 등록하며, `cc-lane` 명령을 홈 아래 `.local/bin` 에 링크합니다. `.local/bin` 이 `PATH` 에 있어야 `cc-lane` 명령을 바로 쓸 수 있습니다.

서명 신원은 다음 순서로 정합니다.

1. `--identity <이름>`
2. 환경 변수 `CC_LANE_SIGN_IDENTITY`
3. 키체인의 유효한 코드 서명 신원 가운데 `Apple Development:` 로 시작하는 것이 정확히 하나일 때의 그 신원

셋 다 없거나 후보가 둘 이상이면 이유를 적고 종료 코드 3 으로 끝납니다. 이때는 `--identity` 로 신원을 지정합니다.

설치가 끝났는지 확인합니다. 종료 코드 0 이면 설치본이 현재 소스와 맞습니다.

```sh
bash Scripts/mkapp.sh --check-installed
```

## 기능 켜는 법

자동 스왑(`auto-swap`), 자동 대여(`auto-lending`), profile 원격 확인(`profile-check`) 세 기능은 기본으로 꺼져 있습니다. 기능은 스위치가 켜져 있고 그 기능의 위험 고지에 동의가 기록되어 있을 때만 동작합니다. 설정 파일을 직접 고쳐 스위치만 켜면 기능은 꺼진 채로 남습니다.

```sh
cc-lane feature status
cc-lane feature enable <auto-swap|auto-lending|profile-check> [--accept-risk]
cc-lane feature disable <auto-swap|auto-lending|profile-check>
```

- `feature status` 는 기능마다 한 줄 `<기능 id>: <상태>` 를 출력합니다. 상태는 `켜짐`·`꺼짐`·`꺼짐(동의 필요)` 중 하나입니다.
- `feature enable` 은 위험 고지를 출력한 뒤 확인을 받습니다. 터미널에서는 `yes` 를 입력합니다. 터미널이 아닌 곳(스크립트 등)에서는 `--accept-risk` 를 붙입니다. 둘 다 없으면 `cc-lane: 거부: consent_required` 로 끝납니다. `--accept-risk` 를 붙여도 고지는 출력됩니다.
- 고지 내용이 바뀌면 다시 확인을 받기 전까지 그 기능은 꺼짐으로 읽힙니다.
- `feature disable` 은 스위치만 끄고 동의 기록은 남깁니다.

다른 명령의 확인:

- `cc-lane borrow enable` 과 `cc-lane borrow start <계정 id>` 는 처음 쓸 때 각각 위험 고지를 출력하고 같은 방식(`yes` 또는 `--accept-risk`)으로 확인을 받습니다.
- `cc-lane account add <id>` 는 등록할 때마다 본인 소유 계정인지 확인을 받습니다. 터미널에서는 `yes` 를, 터미널이 아닌 곳에서는 `--own-account` 를 씁니다. 둘 다 없으면 `cc-lane: 거부: own_account_unconfirmed` 로 끝납니다. 이 확인은 기록되지 않습니다.

메뉴 막대 앱에는 기능을 켜고 끄는 토글이 없고 상태만 표시됩니다.

## 위험 고지

1. 이 도구는 Anthropic 과 관계없는 비공식 도구입니다.
2. Claude Code 공식 문서는 서드파티 개발자가 Claude.ai 자격증명을 보관하거나 중개하는 것을 허용하지 않습니다. 이 도구의 계정 전환과 차용은 자격증명을 키체인 안에서 보관하고 옮기므로, 계정이 예고 없이 제한되거나 정지될 수 있습니다.
3. 본인 소유 계정만 등록하십시오. 다른 사람과 계정이나 자격증명을 나누지 마십시오.
4. 같은 계정을 여러 기기에서 쓰지 마십시오.
5. 조직(Team·Enterprise) 좌석은 조직 정책을 먼저 확인하십시오.
6. 이 도구는 공개 문서로 보장되지 않은 인터페이스에 기대므로 예고 없이 동작을 멈출 수 있습니다. 해당 인터페이스: `api/oauth/profile` 엔드포인트, Claude Code 키체인 항목의 이름과 값 구조, 설정 디렉터리의 `.claude.json` 계정 키, `.credentials.json` 수정 시각에 반응하는 Claude Code 동작, Claude Usage Tracker 환경설정 파일 형식.
7. 사용량 표시에는 별도 서드파티 앱 Claude Usage Tracker 가 필요하고, 그 앱도 Claude 자격증명을 읽고 보관합니다.

## 후원

cc-lane 은 무료 오픈소스입니다. 도움이 됐다면 [GitHub Sponsors](https://github.com/sponsors/Nharu) 로 유지보수를 후원할 수 있습니다. 후원은 선택이며, 후원 여부에 따라 달라지는 기능은 없습니다.

## 라이선스

[MIT](LICENSE)
