import AppKit
import SwiftUI

/// Live state of every privacy permission the app uses.
///
/// At the foot of **both** settings panes, identical in each: a permission is not
/// a captions concern or a prompt concern, it is an app concern, and a user
/// hunting for "why is this not working" should not have to guess which tab keeps
/// the answer.
///
/// Missing grants have explicit recovery actions here, including while the
/// settings sheet covers the main window's status actions.
struct PermissionsIndicator: View {
    /// Re-read on a timer as well as on activation.
    ///
    /// The microphone answers from TCC on every call, so it changes under the
    /// sheet while the user is in System Settings. Polling is affordable here in a
    /// way it would not be in a caption view: three cheap calls, only while a
    /// settings sheet is open, and the alternative is a panel that silently
    /// describes the state it had when it opened.
    private static let refresh = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    private static let panes: [PermissionPane] =
        [.microphone, .screenRecording, .accessibility]

    @State private var granted: [String: Bool] = [:]
    @State private var resetThisLaunch: Set<String> = []

    var body: some View {
        Section("權限 Permissions") {
            ForEach(Self.panes, id: \.tccService) { pane in
                row(pane)
            }
            Text("打開需要權限的開關時才會詢問。除了麥克風，授權後都要重新啟動 App。\n"
                + "You are asked when you turn on a switch that needs it. Except for the microphone, relaunch afterwards.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if !resetThisLaunch.isEmpty {
                Button("重新啟動 App Relaunch") { Permissions.relaunchApp() }
            }
        }
        .onAppear(perform: reload)
        .onReceive(Self.refresh) { _ in reload() }
        .onReceive(NotificationCenter.default.publisher(
            for: NSApplication.didBecomeActiveNotification)) { _ in reload() }
    }

    private func row(_ pane: PermissionPane) -> some View {
        let isGranted = granted[pane.tccService] ?? false
        let wasReset = resetThisLaunch.contains(pane.tccService)
        // A reset removes the entry, so a "granted" answer from a process that
        // resolved it at launch is stale — the reset wins until the next launch.
        let state: RowState = wasReset && (pane != .microphone || !isGranted)
            ? .reset : (isGranted ? .granted : .missing)

        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Image(systemName: state.icon)
                    .foregroundStyle(state.tint)
                    .accessibilityHidden(true)
                Text(pane.title)
                Spacer(minLength: 8)
                Text(state.label)
                    .font(.caption)
                    .foregroundStyle(state.tint)
            }
            Text(state == .reset
                 ? "已重設，重新啟動後會再詢問。\nReset. You will be asked again after a relaunch."
                 : pane.purpose)
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if state != .granted {
                Button("\(PermissionPane.buttonTitle) · \(pane.title)") { pane.open() }
                    .font(.caption)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(pane.title) \(state.label)")
    }

    private func reload() {
        var next: [String: Bool] = [:]
        for pane in Self.panes { next[pane.tccService] = pane.isGranted }
        granted = next
        resetThisLaunch = Permissions.resetServices
    }

    private enum RowState {
        case granted, missing, reset

        var icon: String {
            switch self {
            case .granted: return "checkmark.circle.fill"
            case .missing: return "exclamationmark.triangle.fill"
            case .reset: return "arrow.clockwise.circle.fill"
            }
        }

        var label: String {
            switch self {
            case .granted: return "已授權 Allowed"
            case .missing: return "未授權 Not allowed"
            case .reset: return "已重設 Reset"
            }
        }

        var tint: Color {
            switch self {
            case .granted: return CaptionTheme.Palette.mic
            case .missing: return .orange
            case .reset: return CaptionTheme.Palette.privacy
            }
        }
    }
}
