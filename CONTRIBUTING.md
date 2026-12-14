# Contributing

[English](#english) | [한국어](#한국어)

## English

Issues and pull requests are both welcome. For security vulnerabilities, follow [SECURITY.md](SECURITY.md) instead of opening an issue.

### Build and test

```sh
swift build --build-tests
swift test --skip RealKeychainFixtureSuite
```

### CI for pull requests from forks

- A pull request from a fork runs only the build and the fast tests above, on a GitHub-hosted macOS runner.
- The full CI (including the STRICT canary on the self-hosted runner) does not run on fork pull requests. A maintainer reviews the change and then moves it to a branch in this repository to run the full CI.

### Not accepted

Contributions that change the default-off state of auto swap (`auto-swap`), auto lending (`auto-lending`), or profile remote check (`profile-check`) are not accepted.

## 한국어

이슈와 PR 을 모두 받습니다. 보안 취약점은 이슈 대신 [SECURITY.md](SECURITY.md) 를 따라 제보해 주십시오.

### 빌드와 시험

```sh
swift build --build-tests
swift test --skip RealKeychainFixtureSuite
```

### 포크 PR 의 CI

- 포크에서 온 PR 은 GitHub 호스트 macOS 러너에서 위의 빌드와 빠른 시험만 돕니다.
- 전체 CI(자기호스트 러너의 STRICT 카나리 등)는 포크 PR 에서 돌지 않습니다. 관리자가 변경 내용을 본 뒤 이 저장소 안의 브랜치로 옮겨 전체 CI 를 돌립니다.

### 받지 않는 기여

자동 스왑(`auto-swap`), 자동 대여(`auto-lending`), profile 원격 확인(`profile-check`)의 기본 꺼짐을 바꾸는 기여는 받지 않습니다.
