import AppKit
import SwiftUI

/// 등록 창 씬의 id. 메뉴의 두 진입점과 씬 선언이 같은 값을 쓴다.
enum AccountRegistrationWindow {
    static let id = "account-registration"
    static let title = "계정 등록"
}

/// 등록 창을 여는 단추 — 창을 열고 앱을 앞으로 가져온다. 메뉴바 앱은 활성화하지 않으면 새 창이 다른 앱
/// 뒤에 뜬다.
struct AccountRegistrationButton: View {
    let title: String
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button(title) {
            openWindow(id: AccountRegistrationWindow.id)
            NSApp.activate()
        }
        .focusable(false)
    }
}

/// 등록 창 — 폭 420 pt, 높이는 내용에 맞춘다. 흐름은 델리게이트가 쥐고 이 뷰는 관찰만 한다.
struct AccountRegistrationView: View {
    let flow: AccountRegistrationFlow
    /// 창이 닫힐 때. 진행 중인 로그인 프로세스를 끝낸다.
    let onClose: () -> Void

    @State private var name = ""
    /// 본인 계정 확인. 뷰 상태라 창을 새로 열 때마다 풀린 채로 시작한다.
    @State private var ownAccountConfirmed = false
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            content
        }
        .padding(20)
        .frame(width: 420, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .onDisappear(perform: onClose)
    }

    @ViewBuilder
    private var content: some View {
        switch flow.stage {
        case .input(let message):
            inputStage(message: message, busy: false)
        case .registering:
            inputStage(message: nil, busy: true)
        case .waitingForLogin(let account, let loginURL):
            progressTitle("로그인을 기다리는 중\u{2026}")
            accountLine(account)
            buttons {
                if let loginURL {
                    Button("브라우저에서 다시 열기") { openURL(loginURL) }
                }
                Spacer()
                Button("취소") { flow.cancel() }
                    .keyboardShortcut(.cancelAction)
            }
        case .enabling(let account):
            progressTitle("무인 사용을 켜는 중\u{2026}")
            accountLine(account)
            buttons {
                Spacer()
                Button("취소") { flow.cancel() }
                    .keyboardShortcut(.cancelAction)
            }
        case .completed(let account):
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 22))
                    .foregroundStyle(MenuTokens.green)
                Text("등록을 마쳤습니다")
                    .font(.system(size: 13, weight: .semibold))
            }
            accountLine(account)
            buttons {
                Spacer()
                closeButton
            }
        case .failed(let account, let failure):
            accountLine(account)
            failureCard(failure)
            buttons {
                if let retryTitle = Self.retryTitle(failure.retry) {
                    Button(retryTitle) { flow.retry() }
                }
                Spacer()
                closeButton
            }
        }
    }

    // MARK: - 입력

    @ViewBuilder
    private func inputStage(message: String?, busy: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("계정 이름")
                .font(.system(size: 12, weight: .medium))
            TextField("", text: $name)
                .textFieldStyle(.roundedBorder)
                .disabled(busy)
                .onSubmit(submit)
                .onChange(of: name) { flow.clearMessage() }
            if let message {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(MenuTokens.orange)
                    Text(message)
                        .font(.system(size: 11))
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else if !name.isEmpty {
                Text(flow.previewPath(for: name))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        VStack(alignment: .leading, spacing: 6) {
            Text(AccountRegistrationFlow.ownAccountNotice.joined(separator: " "))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Toggle(AccountRegistrationFlow.ownAccountConfirmationText, isOn: $ownAccountConfirmed)
                .toggleStyle(.checkbox)
                .font(.system(size: 12))
                .disabled(busy)
        }
        buttons {
            if busy { ProgressView().controlSize(.small) }
            Spacer()
            Button("취소") { dismissWindow(id: AccountRegistrationWindow.id) }
                .keyboardShortcut(.cancelAction)
            Button("등록하고 로그인", action: submit)
                .keyboardShortcut(.defaultAction)
                .disabled(name.isEmpty || !ownAccountConfirmed || busy)
        }
    }

    private func submit() {
        guard !name.isEmpty, ownAccountConfirmed else { return }
        flow.register(name: name, ownAccountConfirmed: ownAccountConfirmed)
    }

    // MARK: - 조각

    private func progressTitle(_ text: String) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(text)
                .font(.system(size: 13, weight: .semibold))
        }
    }

    private func accountLine(_ account: RegistrationAccount) -> some View {
        HStack(spacing: 7) {
            AccountAvatar(id: account.id, accent: false, size: 18)
            Text(account.id)
                .font(.system(size: 13, weight: .semibold))
            Text(flow.displayPath(account.configDir))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    private func failureCard(_ failure: RegistrationFailure) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12))
                .foregroundStyle(MenuTokens.orange)
            VStack(alignment: .leading, spacing: 3) {
                if let title = failure.title {
                    Text(title)
                        .font(.system(size: 12, weight: .semibold))
                }
                if let detail = failure.detail {
                    Text(detail)
                        .font(.system(size: 11))
                        .foregroundStyle(failure.title == nil ? Color.primary : Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .card(tint: MenuTokens.orange)
    }

    private var closeButton: some View {
        Button("닫기") { dismissWindow(id: AccountRegistrationWindow.id) }
            .keyboardShortcut(.defaultAction)
    }

    private func buttons<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 8) { content() }
            .padding(.top, 4)
    }

    static func retryTitle(_ retry: RegistrationRetry) -> String? {
        switch retry {
        case .terminalLogin: return "터미널에서 로그인"
        case .enableUnattended: return "무인 사용 다시 켜기"
        case .none: return nil
        }
    }
}
