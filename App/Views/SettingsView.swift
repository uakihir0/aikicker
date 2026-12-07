import AikickerCore
import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var reveal = false
    @State private var launchAtLogin = false

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                ForEach(SecretKey.allCases) { key in
                    LabeledContent {
                        Group {
                            if reveal || key.isPlain {
                                TextField("", text: secret(key), prompt: Text(key.rawValue))
                            } else {
                                SecureField("", text: secret(key), prompt: Text(key.rawValue))
                            }
                        }
                        .font(.body.monospaced())
                    } label: {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(key.label)
                            Text(key.help).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                Toggle("表示", isOn: $reveal)
            } header: {
                Text("API キー")
            } footer: {
                Text("キーチェーンに保存します")
            }

            Section("Devin") {
                TextField("Organization ID", text: $model.config.devin.orgId.orEmpty, prompt: Text("空なら API キー欄の値"))
                TextField("API URL", text: $model.config.devin.baseUrl)
            }

            Section {
                TextField("モデル", text: $model.config.llm.model)
                Picker("推論の強さ", selection: $model.config.llm.effort.orEmpty) {
                    Text("既定").tag("")
                    Text("low").tag("low")
                    Text("medium").tag("medium")
                    Text("high").tag("high")
                    Text("max").tag("max")
                }
                Toggle("構造化出力", isOn: $model.config.llm.jsonSchema)
                TextField("エンドポイント", text: $model.config.llm.baseUrl)
            } header: {
                Text("LLM（OpenCode Go）")
            }

            Section {
                Toggle("Discord に通知", isOn: Binding(
                    get: { model.config.notify.discord != nil },
                    set: { model.config.notify.discord = $0 ? (model.config.notify.discord ?? DiscordSettings()) : nil }
                ))
                if model.config.notify.discord != nil {
                    TextField("チャンネル ID", text: Binding(
                        get: { model.config.notify.discord?.channelId ?? "" },
                        set: { model.config.notify.discord?.channelId = $0 }
                    ))
                    TokenListEditor(title: "指示できるユーザー", tokens: Binding(
                        get: { model.config.notify.discord?.allowedUserIds ?? [] },
                        set: { model.config.notify.discord?.allowedUserIds = $0 }
                    ), placeholder: "ユーザー ID")
                    TextField("メンション", text: Binding(
                        get: { model.config.notify.discord?.mention ?? "" },
                        set: { model.config.notify.discord?.mention = $0.isEmpty ? nil : $0 }
                    ), prompt: Text("<@&ROLE_ID>"))
                    if model.config.notify.discord?.allowedUserIds.isEmpty == true {
                        Label("空だと誰でも Devin に指示できます", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                    }
                }
            } header: {
                Text("通知")
            } footer: {
                Text("オフのときは macOS の通知に出ます")
            }

            Section("既定のポリシー") {
                PolicyOverrideEditor(policy: $model.config.defaults.policy, inherited: Policy())
            }

            Section("アプリ") {
                Picker(selection: $model.prefs.intervalMinutes) {
                    ForEach([1.0, 2, 5, 10, 15, 30, 60, 120], id: \.self) { Text(formatMinutes($0)).tag($0) }
                    if ![1.0, 2, 5, 10, 15, 30, 60, 120].contains(model.prefs.intervalMinutes) {
                        Text(formatMinutes(model.prefs.intervalMinutes)).tag(model.prefs.intervalMinutes)
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("確認の頻度")
                        Text("全セッション共通").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Toggle("起動時に監視を開始", isOn: $model.prefs.watchOnLaunch)
                Toggle("通知", isOn: $model.prefs.systemNotifications)
                Toggle("ログイン時に起動", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, v in if model.launchAtLogin != v { model.launchAtLogin = v } }
                Toggle("ドライラン", isOn: $model.prefs.dryRun)
                    .help("Devin に送らず、判断だけ行います")
                LabeledContent("データの場所") {
                    Button("Finder で表示") { NSWorkspace.shared.activateFileViewerSelecting([AppPaths.config]) }
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .pageBackground()
        .safeAreaInset(edge: .bottom) { SaveBar() }
        .navigationTitle("設定")
        .onAppear { launchAtLogin = model.launchAtLogin }

    }

    private func secret(_ key: SecretKey) -> Binding<String> {
        Binding(get: { model.secrets[key.rawValue] ?? "" }, set: { model.secrets[key.rawValue] = $0 })
    }
}

struct ActivityView: View {
    @Environment(AppModel.self) private var model
    @State private var filter = ""
    @State private var errorsOnly = false

    var body: some View {
        let entries = model.logs.filter { e in
            (!errorsOnly || e.isError) && (filter.isEmpty || e.text.localizedCaseInsensitiveContains(filter))
        }
        ScrollViewReader { proxy in
            List(entries) { e in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(e.date.formatted(date: .omitted, time: .standard)).foregroundStyle(.secondary).monospacedDigit()
                    Text(e.text).foregroundStyle(e.isError ? .red : .primary).textSelection(.enabled)
                }
                .font(.callout.monospaced())
                .id(e.id)
            }
            .scrollContentBackground(.hidden)
            .onChange(of: model.logs.count) {
                if let last = entries.last { proxy.scrollTo(last.id, anchor: .bottom) }
            }
        }
        .pageBackground()
        .searchable(text: $filter, prompt: "検索")
        .navigationTitle("アクティビティ")
        .toolbar {
            ToolbarItemGroup {
                Toggle(isOn: $errorsOnly) { Label("エラーのみ", systemImage: "exclamationmark.triangle") }
                Button { NSWorkspace.shared.activateFileViewerSelecting([AppPaths.log]) } label: {
                    Label("ログファイル", systemImage: "doc.text.magnifyingglass")
                }
                Button { model.clearLogs() } label: { Label("消去", systemImage: "trash") }
            }
        }
    }
}
