import SwiftUI

// 메뉴바 씬의 내용. 이 파일의 뷰는 **관찰만** 한다 — `EngineState` 와 동작 위임을 받은 그대로
// 읽고 부를 뿐 어떤 상태도 선언하지 않는다. 씬의 내용은 메뉴가 열릴 때만 만들어지므로, 여기
// 선언한 상태가 엔진·타이머를 붙들면 그 수명이 메뉴 표시에 묶인다.

/// 상단바 라벨. 토글이 켜진 계정만 싣는다. 숫자는 고정폭이라 갱신마다 바가 떨리지 않는다.
struct MenuBarLabel: View {
    let state: EngineState

    var body: some View {
        Text(state.menuBarTitle)
            .monospacedDigit()
    }
}

struct MenuContentView: View {
    let state: EngineState
    let actions: any MenuActions

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            banners
            Divider()
            if state.rows.isEmpty {
                Text("표시할 계정이 없습니다")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(state.rows) { row in
                    AccountRowView(row: row, actions: actions)
                }
            }
            Divider()
            HStack {
                SettingsLink { Text("설정…") }
                Spacer()
                Button("종료") { actions.quit() }
            }
        }
        .padding(12)
        .frame(width: 360)
    }

    private var header: some View {
        HStack {
            Circle()
                .fill(healthColor)
                .frame(width: 8, height: 8)
            Text(healthText)
            Spacer()
            if let lastTickAt = state.lastTickAt {
                Text(lastTickAt, style: .time)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var banners: some View {
        if state.notifications.showsDeniedBanner {
            BannerView(text: NotificationGate.deniedBannerText,
                       buttonTitle: "시스템 설정 열기") { actions.openNotificationSettings() }
        }
        if state.notifications.phase == .priming {
            BannerView(text: NotificationGate.primingText,
                       buttonTitle: "알림 허용") { actions.acceptNotificationPriming() }
        }
        if state.keychain == .locked {
            BannerView(text: "키체인이 잠겨 있습니다. 잠금이 풀릴 때까지 자격증명 작업을 하지 않습니다.",
                       buttonTitle: nil) {}
        }
        if let problem = state.configProblem {
            BannerView(text: problem, buttonTitle: nil) {}
        }
        if let problem = state.stateProblem {
            BannerView(text: problem, buttonTitle: nil) {}
        }
    }

    private var healthColor: Color {
        switch state.health {
        case .ok: return .green
        case .usageUnknown: return .gray
        case .degraded: return .orange
        }
    }

    private var healthText: String {
        switch state.health {
        case .ok: return "정상"
        case .usageUnknown: return "사용량을 알 수 없음"
        case .degraded: return "저하"
        }
    }
}

struct AccountRowView: View {
    let row: AccountRow
    let actions: any MenuActions

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(row.id)
                if row.isMonitorOnly {
                    Text("모니터 전용")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text(row.lanes.joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            Text("5시간 \(AccountPresentation.percentText(row.usage.fiveHour))")
                .monospacedDigit()
            Text("주간 \(AccountPresentation.percentText(row.usage.sevenDay))")
                .monospacedDigit()
            Toggle("상단바 표시", isOn: Binding(
                get: { row.showsInMenuBar },
                set: { actions.setShowInMenuBar($0, slug: row.id) }))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .labelsHidden()
                .help("상단바 표시")
        }
    }
}

struct BannerView: View {
    let text: String
    let buttonTitle: String?
    let action: () -> Void

    var body: some View {
        HStack(alignment: .top) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(text)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            if let buttonTitle {
                Button(buttonTitle, action: action)
            }
        }
        .padding(8)
        .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
    }
}

/// 설정 창 — 계정별 상단바 표시 토글.
struct SettingsView: View {
    let state: EngineState
    let actions: any MenuActions

    var body: some View {
        Form {
            Section("상단바 표시") {
                if state.rows.isEmpty {
                    Text("표시할 계정이 없습니다")
                        .foregroundStyle(.secondary)
                }
                ForEach(state.rows) { row in
                    Toggle(row.id, isOn: Binding(
                        get: { row.showsInMenuBar },
                        set: { actions.setShowInMenuBar($0, slug: row.id) }))
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 360)
        .padding()
    }
}
