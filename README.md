English | [한국어](README.ko.md)

# cc-lane

## About

cc-lane is an unofficial local tool for managing the multiple Claude Code configuration directories (accounts) that one person owns, from the macOS menu bar. It consists of a menu bar app and the `cc-lane` command-line tool.

The app's user interface is available in Korean only.

## Requirements

- macOS 14 or later
- Swift 6 toolchain (Xcode)
- A valid code signing identity in your keychain (an `Apple Development:` identity). The install script signs the app with it.
- Claude Code
- For usage display: Claude Usage Tracker, a separate third-party app

## Installation

```sh
git clone https://github.com/Nharu/cc-lane.git
cd cc-lane
bash Scripts/mkapp.sh --install --register-login-item
```

This builds and signs the app, installs it to `/Applications/cc-lane.app`, registers it as a login item, and links the `cc-lane` command into `.local/bin` under your home directory. Put `.local/bin` on your `PATH` to run `cc-lane` directly.

The signing identity is chosen in this order:

1. `--identity <name>`
2. The `CC_LANE_SIGN_IDENTITY` environment variable
3. The one valid code signing identity in your keychain whose name starts with `Apple Development:`, when there is exactly one

If none of these applies, or there is more than one candidate, the script prints the reason and exits with code 3. In that case, pass the identity with `--identity`.

Check the installation. Exit code 0 means the installed app matches the current source.

```sh
bash Scripts/mkapp.sh --check-installed
```

## Turning features on

Three features are off by default: auto swap (`auto-swap`), auto lending (`auto-lending`), and profile remote check (`profile-check`). A feature works only when its switch is on and your consent to its risk notice is recorded. Turning on only the switch by editing the configuration file leaves the feature off.

```sh
cc-lane feature status
cc-lane feature enable <auto-swap|auto-lending|profile-check> [--accept-risk]
cc-lane feature disable <auto-swap|auto-lending|profile-check>
```

- `feature status` prints one line `<feature id>: <state>` per feature. The state is one of `켜짐` (on), `꺼짐` (off), and `꺼짐(동의 필요)` (off, consent required).
- `feature enable` prints the risk notice and then asks for confirmation. In a terminal, type `yes`. Outside a terminal (in a script, for example), add `--accept-risk`. Without either, it ends with `cc-lane: 거부: consent_required`. The notice is printed even with `--accept-risk`.
- When a notice changes, the feature reads as off until you confirm again.
- `feature disable` turns off only the switch and keeps the consent record.

Confirmation in other commands:

- `cc-lane borrow enable` and `cc-lane borrow start <account id>` each print a risk notice on first use and ask for confirmation the same way (`yes` or `--accept-risk`).
- `cc-lane account add <id>` asks you to confirm that the account is your own every time you register one. Type `yes` in a terminal, or pass `--own-account` outside a terminal. Without either, it ends with `cc-lane: 거부: own_account_unconfirmed`. This confirmation is not recorded.

The menu bar app has no toggles for these features; it only shows their state.

## Risk notice

1. This is an unofficial tool, not affiliated with Anthropic.
2. The official Claude Code documentation does not allow third-party developers to store or relay Claude.ai credentials. This tool's account switching and borrowing store and move credentials within the keychain, so your account may be restricted or suspended without notice.
3. Register only accounts you own. Do not share accounts or credentials with other people.
4. Do not use the same account on more than one device.
5. For organization (Team or Enterprise) seats, check your organization's policy first.
6. This tool depends on interfaces that no public documentation guarantees, so it may stop working without notice. These interfaces are: the `api/oauth/profile` endpoint, the name and value structure of the Claude Code keychain item, the account keys in `.claude.json` in the configuration directory, Claude Code's behavior in response to the modification time of `.credentials.json`, and the Claude Usage Tracker preferences file format.
7. Usage display requires Claude Usage Tracker, a separate third-party app, which also reads and stores Claude credentials.

## Sponsor

cc-lane is free and open source. If it is useful to you, you can support its maintenance through [GitHub Sponsors](https://github.com/sponsors/Nharu). Sponsorship is optional and changes nothing in the app: every feature works the same with or without it.

## License

[MIT](LICENSE)
