import SwiftUI
import FlowTranslateCore

/// Every stored meeting, newest first, with what can be done to it.
struct MeetingHistoryView: View {
    @ObservedObject var vm: CaptureViewModel
    let history: MeetingHistory
    @Environment(\.dismiss) private var dismiss

    /// Nil until the first read finishes.
    @State private var meetings: [MeetingListItem]?
    @State private var deleting: MeetingListItem?
    @State private var outcome: StatusLine?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("會議紀錄 Meeting history").font(.system(size: 15, weight: .bold))
                Text("只存在這台 Mac，不會自動刪除。Stored only on this Mac, never deleted automatically.")
                    .font(.caption).foregroundStyle(.secondary)
                if !vm.canSwitchMeeting {
                    Text("會議或摘要進行中，結束後才能開啟舊會議 Older meetings open once the current work is done")
                        .font(.caption).foregroundStyle(.orange)
                }
                if let outcome {
                    Text(outcome.text).font(.caption).foregroundStyle(outcome.color)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(16)
            Divider()
            list.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack(alignment: .firstTextBaseline) {
                size
                Spacer()
                Button("完成 Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
        .frame(width: 600, height: 460)
        .task { await reload() }
        .confirmationDialog(
            "刪除這場會議？ Delete this meeting?",
            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
            titleVisibility: .visible, presenting: deleting
        ) { meeting in
            Button("移到垃圾桶 Move to Trash", role: .destructive) {
                attempt { try vm.deleteMeeting(meeting) }
                Task { await reload() }
            }
            Button("取消 Cancel", role: .cancel) {}
        } message: { meeting in
            Text("\(Self.start(meeting)) · \(meeting.sentenceCount) 句 sentences")
        }
    }

    @ViewBuilder private var list: some View {
        if let meetings {
            if meetings.isEmpty {
                Text("還沒有會議紀錄 No meetings yet").foregroundStyle(.secondary)
            } else {
                List(meetings) { row($0) }
            }
        } else {
            ProgressView().controlSize(.small)
        }
    }

    @ViewBuilder private var size: some View {
        let bytes = (meetings ?? []).reduce(0) { $0 + $1.bytes }
        let total = bytes.formatted(.byteCount(style: .file))
        if bytes > MeetingHistory.sizeNoticeBytes {
            Text("已使用 \(total)，可刪除不再需要的會議 Using \(total). Consider deleting old meetings.")
                .font(.caption).foregroundStyle(.orange)
        } else {
            Text("共 \(meetings?.count ?? 0) 場 meetings · \(total)").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func row(_ meeting: MeetingListItem) -> some View {
        let isLive = vm.asrState.isMeetingActive && meeting.url == vm.openMeetingFile
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Text(Self.start(meeting)).font(.system(size: 13, weight: .semibold))
                if isLive {
                    badge("進行中 Live", CaptionTheme.Palette.mic)
                } else if meeting.session.isActive {
                    badge("未正常結束 Interrupted", .orange)
                }
                if meeting.hasSummary { badge("有摘要 Summary", CaptionTheme.Palette.privacy) }
            }
            Text("\(Self.length(meeting)) · \(meeting.sentenceCount) 句 sentences · \(Self.languages(meeting))")
                .font(.caption).foregroundStyle(.secondary)
            Text(meeting.firstSentence).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            HStack(spacing: 8) {
                Button("開啟 Open") { open(meeting) }
                    .disabled(!vm.canSwitchMeeting)
                Button("匯出 Export") { attempt { try vm.exportMeeting(meeting) { outcome = $0 } } }
                Button("摘要 Summarize") {
                    if open(meeting) { Task { await vm.generateSummary() } }
                }
                .disabled(!vm.canSwitchMeeting || vm.audioSourcesLocked)
                Button("刪除 Delete", role: .destructive) { deleting = meeting }
                    .disabled(isLive || (meeting.url == vm.openMeetingFile && !vm.canSwitchMeeting))
            }
            .controlSize(.small)
        }
        .padding(.vertical, 4)
    }

    private func badge(_ text: String, _ color: Color) -> some View {
        Text(text).font(.system(size: 10, weight: .semibold)).foregroundStyle(color)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(color.opacity(0.14), in: Capsule())
    }

    @discardableResult
    private func open(_ meeting: MeetingListItem) -> Bool {
        guard attempt({ try vm.openMeeting(meeting) }) else { return false }
        dismiss()
        return true
    }

    @discardableResult
    private func attempt(_ action: () throws -> Void) -> Bool {
        do {
            try action()
            outcome = nil
            return true
        } catch {
            CaptureViewModel.log.error("history: \(String(reflecting: error), privacy: .public)")
            outcome = .problem("操作失敗，檔案可能已移動或損壞 That did not work. The file may be moved or damaged.")
            return false
        }
    }

    private func reload() async {
        let history = history
        meetings = await Task.detached(priority: .userInitiated) { history.items() }.value
    }

    private static func start(_ meeting: MeetingListItem) -> String {
        meeting.session.startedAt.formatted(date: .abbreviated, time: .shortened)
    }

    private static func length(_ meeting: MeetingListItem) -> String {
        Duration.seconds(meeting.duration).formatted(.time(pattern: .hourMinuteSecond))
    }

    private static func languages(_ meeting: MeetingListItem) -> String {
        let target = SecondCaptionLanguage(rawValue: meeting.session.secondLanguage)?.displayName
        return [meeting.session.firstLanguage, target].compactMap(\.self).joined(separator: " → ")
    }
}
