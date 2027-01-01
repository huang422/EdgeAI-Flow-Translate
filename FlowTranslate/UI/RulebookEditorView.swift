import SwiftUI
import FlowTranslateCore

/// Edits the rulebook — the vocabulary that lets a prompt say `NO_DEPS` instead
/// of spelling the constraint out every time.
///
/// Each rule is specified the way an RFC specifies a standard: a stable
/// identifier, a definition, worked examples, per-agent wording, and the source
/// it derives from. The two alias fields are separate on purpose — `aliases` are
/// alternate *identifiers*, `match` are natural-language *phrasings* the matcher
/// recognises — and it is `match` that lets "不要加套件" and "no new libraries"
/// resolve to the same rule.
struct RulebookEditorView: View {
    @Binding var rulebook: PromptRulebook
    @Environment(\.dismiss) private var dismiss
    @State private var selection: UUID?
    @State private var backend: RuleBackend = .claude
    @State private var showIssues = false
    @State private var confirmReset = false

    var body: some View {
        // Read once and handed down: validating walks every phrase of every rule,
        // and this body runs on every keystroke in the detail pane.
        let validation = rulebook.validation()
        VStack(spacing: 0) {
            header
            Divider()
            HSplitView { list(flagging: validation.invalidRuleIDs); detail }
            Divider()
            footer(validation)
        }
        .frame(width: 860, height: 620)
        .background(CaptionTheme.Palette.canvas)
        .preferredColorScheme(.dark)
    }

    private var header: some View {
        HStack {
            Text("規則本 Rulebook").font(.system(size: 14, weight: .semibold))
            Text("\(rulebook.rules.count) 條 rules").font(.caption)
                .foregroundStyle(CaptionTheme.Palette.inkTertiary)
            Spacer()
            Button("完成 Done") { dismiss() }
        }
        .padding(12)
    }

    // MARK: - List

    private func list(flagging invalidRuleIDs: Set<UUID>) -> some View {
        VStack(spacing: 0) {
            List(selection: $selection) {
                ForEach(RuleCategory.allCases) { category in
                    let rules = rulebook.rules(in: category)
                    if !rules.isEmpty {
                        Section(category.displayName) {
                            ForEach(rules) { rule in
                                HStack(spacing: 6) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(rule.symbol)
                                            .font(.system(size: 12, weight: .semibold,
                                                          design: .monospaced))
                                        Text(rule.description)
                                            .font(.system(size: 10))
                                            .foregroundStyle(CaptionTheme.Palette.inkTertiary)
                                            .lineLimit(1)
                                    }
                                    Spacer(minLength: 0)
                                    // So a reported problem can be found. The
                                    // footer names the rule; without this you
                                    // still had to open all 52 to see which.
                                    if invalidRuleIDs.contains(rule.id) {
                                        Image(systemName: "exclamationmark.triangle.fill")
                                            .font(.system(size: 9))
                                            .foregroundStyle(.orange)
                                    }
                                }
                                .tag(rule.id)
                            }
                        }
                    }
                }
            }
            HStack(spacing: 6) {
                Button { addRule() } label: { Image(systemName: "plus") }
                Button { removeSelected() } label: { Image(systemName: "minus") }
                    .disabled(selection == nil)
                Spacer()
                Button("重設為內建 Reset") { confirmReset = true }
                    .font(.caption)
                    .confirmationDialog("重設規則本？ Reset rulebook?", isPresented: $confirmReset, titleVisibility: .visible) {
                        Button("重設 Reset", role: .destructive) { rulebook = PromptStdlib.all }
                        Button("取消 Cancel", role: .cancel) {}
                    } message: {
                        Text("你改過或新增的規則會全部刪除，無法復原。Your edited and added rules are deleted. This cannot be undone.")
                    }
            }
            .padding(8)
        }
        .frame(minWidth: 240)
    }

    // MARK: - Detail

    @ViewBuilder private var detail: some View {
        if let index = rulebook.rules.firstIndex(where: { $0.id == selection }) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 10) {
                        field("符號 Symbol", symbolBinding(index), monospaced: true)
                        Picker("分類 Category", selection: binding(index, \.category)) {
                            ForEach(RuleCategory.allCases) { Text($0.displayName).tag($0) }
                        }
                        .frame(width: 180)
                    }
                    if !PromptRulebook.isValidSymbol(rulebook.rules[index].symbol) {
                        Text("只能用大寫字母、數字和底線 Capitals, digits and underscores only")
                            .font(.caption).foregroundStyle(.orange)
                    }

                    field("定義 Description", binding(index, \.description))

                    Picker("", selection: $backend) {
                        ForEach(RuleBackend.allCases) { Text($0.displayName).tag($0) }
                    }
                    .pickerStyle(.segmented).labelsHidden()

                    // Per-agent wording. Empty falls back to generic, then to
                    // the description — a rule is never rendered blank.
                    field(
                        "\(backend.displayName) 的措辭 Wording（可留空 optional）",
                        Binding(
                            get: { rulebook.rules[index].backends[backend] ?? "" },
                            set: { rulebook.rules[index].backends[backend] = $0.isEmpty ? nil : $0 }
                        )
                    )

                    field("繁中措辭 Chinese wording", Binding(
                        get: { rulebook.rules[index].zhHant ?? "" },
                        set: { rulebook.rules[index].zhHant = $0.isEmpty ? nil : $0 }
                    ))

                    field("正面說法 Positive form（選填 optional）", Binding(
                        get: { rulebook.rules[index].positiveForm ?? "" },
                        set: { rulebook.rules[index].positiveForm = $0.isEmpty ? nil : $0 }
                    ))
                    note("寫出該怎麼做，Claude 會用這句取代禁止句，所以意思要完整。",
                         "Says what to do. Claude gets this instead of the prohibition, so it must say all of it.")

                    Toggle(isOn: binding(index, \.counterIntuitive)) {
                        Text("違反直覺 Counter-intuitive").font(.caption)
                    }
                    // arXiv 2604.07192: such rules are obeyed as rarely as 10% of the time.
                    note("代理容易忽略這種規則，寫上理由較容易被遵守。",
                         "Agents often ignore such rules. A reason makes them easier to follow.")

                    if rulebook.rules[index].counterIntuitive {
                        field("理由 Reason（寫在規則旁 written next to the rule）", Binding(
                            get: { rulebook.rules[index].rationale ?? "" },
                            set: { rulebook.rules[index].rationale = $0.isEmpty ? nil : $0 }
                        ))
                        if (rulebook.rules[index].rationale ?? "").isEmpty {
                            Text("請寫出理由，這種規則才會被遵守 Add the reason, or the rule is likely ignored")
                                .font(.caption).foregroundStyle(.orange)
                        }
                    }

                    lines("口語說法 Phrasings（每行一個 one per line）",
                          index, \.match, height: 70)
                    lines("其他符號名 Aliases（每行一個 one per line）",
                          index, \.aliases, height: 44, monospaced: true)
                    lines("範例 Examples（每行一個 one per line）", index, \.examples, height: 56)

                    field("來源 Source（必填 required）", binding(index, \.source))
                    if rulebook.rules[index].source.trimmingCharacters(in: .whitespaces).isEmpty {
                        Text("請寫出這條規則的來源 Say where this rule comes from")
                            .font(.caption).foregroundStyle(.orange)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        lines("路徑範圍 Paths（選填 optional, glob）", index, \.paths,
                              height: 44, monospaced: true)
                        note("Claude 讀到符合的檔案時才載入這條規則。AGENTS.md 不支援，不會寫入。",
                             "Loaded only when Claude reads a matching file. AGENTS.md cannot do this, so it is left out there.")
                    }
                }
                .padding(12)
            }
        } else {
            VStack {
                Spacer()
                Text("選一條規則來編輯 Select a rule")
                    .font(.caption).foregroundStyle(CaptionTheme.Palette.inkTertiary)
                Spacer()
            }
            .frame(maxWidth: .infinity)
        }
    }

    // MARK: - Field helpers

    private func note(_ chinese: String, _ english: String) -> some View {
        Text(chinese + "\n" + english)
            .font(.caption2).foregroundStyle(CaptionTheme.Palette.inkTertiary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func binding<V>(_ index: Int, _ path: WritableKeyPath<PromptRule, V>) -> Binding<V> {
        Binding(
            get: { rulebook.rules[index][keyPath: path] },
            set: { rulebook.rules[index][keyPath: path] = $0 }
        )
    }

    private func symbolBinding(_ index: Int) -> Binding<String> {
        Binding(
            get: { rulebook.rules[index].symbol },
            set: { rulebook.rules[index].symbol = $0.uppercased() }
        )
    }

    private func field(_ title: String, _ text: Binding<String>, monospaced: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(CaptionTheme.Palette.inkSecondary)
            TextField("", text: text)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12, design: monospaced ? .monospaced : .default))
        }
    }

    private func lines(
        _ title: String, _ index: Int, _ path: WritableKeyPath<PromptRule, [String]>,
        height: CGFloat, monospaced: Bool = false
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(CaptionTheme.Palette.inkSecondary)
            LineListEditor(items: rulebook.rules[index][keyPath: path]) {
                rulebook.rules[index][keyPath: path] = $0
            }
            .id(rulebook.rules[index].id)
            .font(.system(size: 11, design: monospaced ? .monospaced : .default))
            .scrollContentBackground(.hidden)
            .frame(height: height)
            .padding(6)
            .background(RoundedRectangle(cornerRadius: 6).fill(CaptionTheme.Palette.surface))
        }
    }

    /// Every problem, not the count and the first one: the list is 52 rows, so
    /// "13 個問題" alone leaves no way to find the other twelve.
    private func footer(_ validation: PromptRulebook.Validation) -> some View {
        let errors = validation.errors
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                if errors.isEmpty {
                    Label("\(rulebook.rules.count) 條規則 · 全部有效且可追溯 All valid",
                          systemImage: "checkmark.circle")
                        .font(.caption).foregroundStyle(CaptionTheme.Palette.mic)
                } else {
                    Button {
                        showIssues.toggle()
                    } label: {
                        Label("\(errors.count) 個問題 Issues", systemImage: "exclamationmark.triangle")
                            .font(.caption)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.orange)

                    // Offered only when every problem is one this can actually
                    // fix. A rule with a missing source or a bad symbol needs a
                    // human, and a button that silently did nothing for those
                    // would be worse than no button.
                    if validation.isRepairable {
                        Button("修復 Fix") {
                            rulebook = rulebook.repairingPhrasings(using: PromptStdlib.all)
                        }
                        .font(.caption)
                        .help("換回內建的口語說法，你加的不會變 Restores built-in phrasings, yours stay")
                    }
                }
                Spacer()
            }
            if showIssues, !errors.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(errors, id: \.self) { error in
                            Text("• " + error)
                                .font(.caption2)
                                .foregroundStyle(CaptionTheme.Palette.inkSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .frame(maxHeight: 120)
            }
        }
        .padding(10)
    }

    // MARK: - Mutation

    private func addRule() {
        var name = "NEW_RULE"
        var suffix = 1
        while rulebook.symbols.contains(name) {
            suffix += 1
            name = "NEW_RULE_\(suffix)"
        }
        let rule = PromptRule(symbol: name, description: "", source: "")
        rulebook.rules.append(rule)
        selection = rule.id
    }

    private func removeSelected() {
        guard let selection else { return }
        rulebook.rules.removeAll { $0.id == selection }
        self.selection = nil
    }
}

/// A list edited as text, one item per line.
///
/// Keeps what was typed apart from the items it means: showing the cleaned list
/// while typing would delete the Return or the space that was just pressed.
private struct LineListEditor: View {
    let items: [String]
    let commit: ([String]) -> Void
    @State private var text: String

    init(items: [String], commit: @escaping ([String]) -> Void) {
        self.items = items
        self.commit = commit
        _text = State(initialValue: items.joined(separator: "\n"))
    }

    var body: some View {
        TextEditor(text: $text)
            .onChange(of: text) { _, text in
                let typed = Self.items(in: text)
                if typed != items { commit(typed) }
            }
            // Changed from outside, by Reset or Fix.
            .onChange(of: items) { _, items in
                if items != Self.items(in: text) { text = items.joined(separator: "\n") }
            }
    }

    private static func items(in text: String) -> [String] {
        text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }
}
