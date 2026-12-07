import AikickerCore
import SwiftUI

struct TargetsEditorView: View {
    @Environment(AppModel.self) private var model
    @State private var selected: TargetConfig.ID?

    var body: some View {
        @Bindable var model = model
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                List(selection: $selected) {
                    ForEach(model.config.targets) { t in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(t.name.isEmpty ? "（名前なし）" : t.name).font(.body.weight(.medium))
                            Text(t.repos.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        .opacity(t.enabled ? 1 : 0.5)
                        .tag(t.id)
                    }
                    .onMove { model.config.targets.move(fromOffsets: $0, toOffset: $1) }
                }
                .scrollContentBackground(.hidden)
                HStack {
                    Button {
                        var t = TargetConfig(name: "target\(model.config.targets.count + 1)")
                        t.repos = []
                        model.config.targets.append(t)
                        selected = t.id
                    } label: { Image(systemName: "plus") }
                    Button {
                        model.config.targets.removeAll { $0.id == selected }
                        selected = model.config.targets.first?.id
                    } label: { Image(systemName: "minus") }
                    .disabled(selected == nil)
                    Spacer()
                }
                .buttonStyle(.glass)
                .padding(10)
            }
            .frame(width: 240)
            .glassEffect(.regular, in: .rect(cornerRadius: 20))
            .padding([.leading, .vertical], 16)

            Group {
                if let i = model.config.targets.firstIndex(where: { $0.id == selected }) {
                    TargetForm(target: $model.config.targets[i])
                } else {
                    EmptyStateView(title: "ターゲットを選んでください", symbol: "scope",
                                   message: "Devin のセッションを ID かタグで指定して監視します。条件でまとめて監視するなら「自動検出」を使います。")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .pageBackground()
        .safeAreaInset(edge: .bottom) { SaveBar() }
        .navigationTitle("ターゲット")
        .onAppear { if selected == nil { selected = model.config.targets.first?.id } }
    }
}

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
                LabeledContent("作成時のプロンプト") {
                    TextEditor(text: $target.devin.prompt.orEmpty).frame(minHeight: 50)
                }
                TextField("Playbook ID", text: $target.devin.playbookId.orEmpty)
                TextField("ACU の上限", text: $target.devin.maxAcuLimit.asText)
            } header: {
                Text("Devin セッション")
            } footer: {
                Text("セッション ID を書くとそのセッションに固定します。空ならタグ（既定は aikicker:\(target.name.isEmpty ? "<名前>" : target.name)）が付いた最新のセッションを使います。")
            }

            Section {
                LabeledContent("ゴール") {
                    TextEditor(text: $target.goal.description.orEmpty).frame(minHeight: 60)
                }
                ChecksEditor(checks: $target.goal.checks, repos: target.repos)
            } header: {
                Text("ゴール")
            } footer: {
                Text("チェックがなければ、セッションのやり取りを LLM が読んで「完了していて残作業がないか」を判定します。")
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
                TextField("", text: $sessionId, prompt: Text("固定しない"))
                    .font(.body.monospaced())
                Menu {
                    if model.sessions.isEmpty {
                        Text(model.sessionsError ?? "読み込み中…")
                    }
                    ForEach(model.sessions) { s in
                        Button("\(s.title ?? s.sessionId) — \(s.status)") { sessionId = s.sessionId }
                    }
                    Divider()
                    Button("一覧を更新") { Task { await model.refreshSessions() } }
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
        case .pr: "pr — PR の状態"
        case .ci: "ci — PR の CI"
        case .file: "file — リポジトリのファイル"
        case .command: "command — シェルコマンド"
        case .llm: "llm — 受け入れ条件を LLM が判定"
        case .session: "session — やり取りから完了を判定"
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
                TextField("PR 番号（任意）", text: $check.number.asText)
            case .ci:
                repoPicker
                TextField("PR 番号（任意）", text: $check.number.asText)
                TokenListEditor(title: "必須のチェック名", tokens: $check.required, placeholder: "空なら全部")
            case .file:
                repoPicker
                TextField("パス", text: $check.path)
                TextField("ref（任意）", text: $check.ref.orEmpty)
                TextField("含む文字列（任意）", text: $check.contains.orEmpty)
                TextField("正規表現（任意）", text: $check.matches.orEmpty)
                Toggle("ファイルが存在すること", isOn: $check.exists)
            case .command:
                TextField("コマンド", text: $check.run).font(.body.monospaced())
                TextField("作業ディレクトリ（任意）", text: $check.cwd.orEmpty)
                Stepper("タイムアウト \(check.timeoutSeconds) 秒", value: $check.timeoutSeconds, in: 5...3600, step: 5)
            case .llm:
                TextField("受け入れ条件（空ならゴール）", text: $check.criterion.orEmpty, axis: .vertical)
            case .session:
                TextField("追加の完了条件（任意）", text: $check.criterion.orEmpty, axis: .vertical)
                Stepper("直近 \(check.recentMessages) 件のメッセージを読む", value: $check.recentMessages, in: 5...200, step: 5)
            }
        }
        .padding(.vertical, 4)
    }

    private var repoPicker: some View {
        Picker("リポジトリ", selection: $check.repo.orEmpty) {
            Text(repos.count > 1 ? "すべて（PR があるもの）" : "ターゲットのリポジトリ").tag("")
            ForEach(repos, id: \.self) { Text($0).tag($0) }
        }
    }
}
