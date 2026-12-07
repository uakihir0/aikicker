import AikickerCore
import SwiftUI

struct TargetForm: View {
    @Binding var target: TargetConfig
    @Environment(AppModel.self) private var model

    var body: some View {
        let inherited = Policy().applying(model.config.defaults.policy)
        Form {
            Section("基本") {
                TextField("名前", text: $target.name, prompt: Text("英数字と . _ -"))
                Toggle("監視する", isOn: $target.enabled)
                TokenListEditor(title: "リポジトリ", tokens: $target.repos, placeholder: "owner/repo", validate: isValidRepo)
            }

            Section {
                SessionPicker(sessionId: $target.devin.sessionId.orEmpty)
                TokenListEditor(title: "タグ", tokens: $target.devin.tags.orEmpty, placeholder: "aikicker:\(target.name)")
                LabeledContent("作成時の指示") {
                    TextEditor(text: $target.devin.prompt.orEmpty).frame(minHeight: 50)
                }
                TextField("Playbook ID", text: $target.devin.playbookId.orEmpty)
                TextField("ACU の上限", text: $target.devin.maxAcuLimit.asText)
            } header: {
                Text("セッション")
            } footer: {
                Text("ID が空なら、タグが付いた最新のセッションを監視します")
            }

            Section {
                LabeledContent("ゴール") {
                    TextEditor(text: $target.goal.description.orEmpty).frame(minHeight: 60)
                }
                ChecksEditor(checks: $target.goal.checks, repos: target.repos)
            } header: {
                Text("ゴール")
            } footer: {
                Text("チェックがなければ、やり取りから LLM が完了を判定します")
            }

            Section("ポリシー") {
                PolicyOverrideEditor(policy: $target.policy, inherited: inherited)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }
}

/// Session ID field with a menu of the organization's sessions.
struct SessionPicker: View {
    @Binding var sessionId: String
    @Environment(AppModel.self) private var model

    var body: some View {
        LabeledContent("セッション ID") {
            HStack {
                TextField("", text: $sessionId, prompt: Text("タグで探す"))
                    .font(.body.monospaced())
                Menu {
                    if model.sessions.isEmpty {
                        Text(model.sessionsError ?? "読み込み中…")
                    }
                    ForEach(model.sessions) { s in
                        Button("\(s.title ?? s.sessionId) — \(s.status)") { sessionId = s.sessionId }
                    }
                    Divider()
                    Button("更新") { Task { await model.refreshSessions() } }
                } label: {
                    Image(systemName: "list.bullet")
                }
                .menuStyle(.button)
                .fixedSize()
                .task { if model.sessions.isEmpty { await model.refreshSessions() } }
            }
        }
    }
}

struct ChecksEditor: View {
    @Binding var checks: [Check]
    var repos: [String]

    var body: some View {
        ForEach($checks) { $check in
            CheckRow(check: $check, repos: repos) {
                checks.removeAll { $0.id == check.id }
            }
        }
        HStack {
            Menu {
                ForEach(CheckType.allCases, id: \.self) { type in
                    Button(Self.title(type)) { checks.append(Check(type: type)) }
                }
            } label: {
                Label("チェックを追加", systemImage: "plus.circle")
            }
            .fixedSize()
            Spacer()
        }
    }

    static func title(_ t: CheckType) -> String {
        switch t {
        case .pr: "PR"
        case .ci: "CI"
        case .file: "ファイル"
        case .command: "コマンド"
        case .llm: "LLM 判定"
        case .session: "完了判定"
        }
    }
}

struct CheckRow: View {
    @Binding var check: Check
    var repos: [String]
    var onDelete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(ChecksEditor.title(check.type)).font(.callout.weight(.semibold))
                Spacer()
                Button(role: .destructive, action: onDelete) { Image(systemName: "trash") }
                    .buttonStyle(.borderless)
            }
            switch check.type {
            case .pr:
                repoPicker
                Picker("状態", selection: $check.state) {
                    Text("マージ済み").tag(PRState.merged)
                    Text("オープン").tag(PRState.open)
                }
                TextField("PR 番号", text: $check.number.asText)
            case .ci:
                repoPicker
                TextField("PR 番号", text: $check.number.asText)
                TokenListEditor(title: "必須チェック", tokens: $check.required, placeholder: "空ならすべて")
            case .file:
                repoPicker
                TextField("パス", text: $check.path)
                TextField("ref", text: $check.ref.orEmpty)
                TextField("含む文字列", text: $check.contains.orEmpty)
                TextField("正規表現", text: $check.matches.orEmpty)
                Toggle("存在する", isOn: $check.exists)
            case .command:
                TextField("コマンド", text: $check.run).font(.body.monospaced())
                TextField("作業ディレクトリ", text: $check.cwd.orEmpty)
                Stepper("タイムアウト \(check.timeoutSeconds) 秒", value: $check.timeoutSeconds, in: 5...3600, step: 5)
            case .llm:
                TextField("条件", text: $check.criterion.orEmpty, prompt: Text("空ならゴール"), axis: .vertical)
            case .session:
                TextField("追加の条件", text: $check.criterion.orEmpty, axis: .vertical)
                Stepper("直近 \(check.recentMessages) 件を読む", value: $check.recentMessages, in: 5...200, step: 5)
            }
        }
        .padding(.vertical, 4)
    }

    private var repoPicker: some View {
        Picker("リポジトリ", selection: $check.repo.orEmpty) {
            Text("すべて").tag("")
            ForEach(repos, id: \.self) { Text($0).tag($0) }
        }
    }
}
