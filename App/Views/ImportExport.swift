import AikickerCore
import SwiftUI
import UniformTypeIdentifiers

/// The exported file.
struct SettingsDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.yaml]
    var text: String
    init(text: String) { self.text = text }
    init(configuration: ReadConfiguration) throws {
        text = String(decoding: configuration.file.regularFileContents ?? Data(), as: UTF8.self)
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}

/// Import / export state shared by the toolbar, menus, the transfer screen and the welcome screen.
@MainActor @Observable
final class ImportExportController {
    var showImporter = false
    var showExporter = false
    var exportDocument = SettingsDocument(text: "")
    var pending: PendingImport?
    var error: String?

    func beginExport(_ model: AppModel) {
        if model.hasUnsavedChanges { model.save() }
        do {
            exportDocument = SettingsDocument(text: try model.exportText())
            showExporter = true
        } catch {
            self.error = error.localizedDescription
        }
    }

    func handleImport(_ result: Result<URL, Error>, _ model: AppModel) {
        switch result {
        case .success(let url):
            do { pending = PendingImport(bundle: try model.readImport(url)) } catch { self.error = error.localizedDescription }
        case .failure(let e):
            error = e.localizedDescription
        }
    }
}

struct PendingImport: Identifiable {
    let id = UUID()
    let bundle: SettingsBundle
}

/// What a bundle contains, one line per section.
struct BundleSummary: View {
    var bundle: SettingsBundle
    var replacing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let c = bundle.config {
                row("slider.horizontal.3", "設定", "ターゲット \(c.targets.count) 件 · 自動検出 \(c.discover.count) 件 · モデル \(c.llm.model)\(c.notify.discord != nil ? " · Discord 通知" : "")")
            } else {
                row("slider.horizontal.3", "設定", replacing ? "含まれていません（今の設定のまま）" : "なし", missing: true)
            }
            let keys = SecretKey.allCases.map(\.rawValue).filter { bundle.secrets[$0].nonEmpty != nil }
                + bundle.secrets.keys.filter { k in !SecretKey.allCases.contains { $0.rawValue == k } }.sorted()
            if keys.isEmpty {
                row("key.fill", "API キーとトークン", replacing ? "含まれていません（今のキーのまま）" : "未設定", missing: true)
            } else {
                row("key.fill", "API キーとトークン \(keys.count) 件", keys.joined(separator: ", "))
            }
            if let st = bundle.state, !st.targets.isEmpty {
                row("clock.arrow.circlepath", "監視の状態", "\(st.targets.count) ターゲットの記録（kick 回数・エスカレーション・LLM の判定）")
            } else {
                row("clock.arrow.circlepath", "監視の状態", replacing ? "含まれていません（今の状態のまま）" : "記録なし", missing: true)
            }
            if let a = bundle.app {
                row("gearshape", "アプリの設定", "間隔 \(formatMinutes(a.intervalMinutes))\(a.dryRun ? " · ドライラン" : "")\(a.watchOnLaunch ? " · 起動時に監視" : "")")
            }
        }
    }

    private func row(_ symbol: String, _ title: String, _ detail: String, missing: Bool = false) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol)
                .frame(width: 22)
                .foregroundStyle(missing ? Color.secondary : Color.accentColor)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.callout.weight(.semibold))
                Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .opacity(missing ? 0.7 : 1)
    }
}

/// Export everything from this Mac, or import everything from another one.
struct TransferView: View {
    @Environment(AppModel.self) private var model
    @Environment(ImportExportController.self) private var io

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                SectionHeader(title: "移行", subtitle: "設定・API キー・監視の状態・アプリの設定を 1 つのファイルにまとめて、別の Mac に丸ごと移せます。")
                GlassEffectContainer(spacing: 20) {
                    HStack(alignment: .top, spacing: 20) {
                        panel(
                            symbol: "square.and.arrow.up",
                            title: "すべてをエクスポート",
                            message: "この Mac の aikicker をまるごと書き出します。",
                            bundle: SettingsBundle(config: model.savedConfig, secrets: model.savedSecrets, app: model.prefs, state: model.state),
                            replacing: false
                        ) {
                            Label("API キーとトークンがそのまま含まれます。ファイルの扱いに注意してください。", systemImage: "exclamationmark.shield.fill")
                                .font(.caption).foregroundStyle(.orange)
                            Button { io.beginExport(model) } label: {
                                Label("エクスポート…", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.glassProminent)
                            .controlSize(.large)
                        }
                        panel(
                            symbol: "square.and.arrow.down",
                            title: "すべてをインポート",
                            message: "エクスポートしたファイルを読み込み、含まれているものをすべて置き換えます。適用する前に内容を確認できます。",
                            bundle: nil,
                            replacing: true
                        ) {
                            Button { io.showImporter = true } label: {
                                Label("ファイルを選んでインポート…", systemImage: "square.and.arrow.down").frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.glassProminent)
                            .controlSize(.large)
                        }
                    }
                }
            }
            .padding(24)
        }
        .pageBackground()
        .navigationTitle("移行")
    }

    private func panel<Actions: View>(symbol: String, title: String, message: String, bundle: SettingsBundle?, replacing: Bool,
                                      @ViewBuilder actions: () -> Actions) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: symbol)
                    .font(.title2)
                    .frame(width: 48, height: 48)
                    .glassEffect(.regular.tint(Color.accentColor.opacity(0.25)), in: .circle)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.title3.bold())
                    Text(message).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            if let bundle {
                BundleSummary(bundle: bundle, replacing: replacing)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text("置き換わるもの").font(.callout.weight(.semibold))
                    Text("設定 · API キーとトークン · 監視の状態 · アプリの設定").font(.caption).foregroundStyle(.secondary)
                    Text("ファイルに含まれていない項目は、今の内容のまま残ります。").font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            actions()
        }
        .padding(22)
        .frame(maxWidth: .infinity, minHeight: 360, alignment: .topLeading)
        .glassEffect(.regular, in: .rect(cornerRadius: 26))
    }
}

/// Confirmation sheet listing what an import will replace.
struct ImportPreview: View {
    var bundle: SettingsBundle
    var onApply: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("インポートの確認", systemImage: "square.and.arrow.down").font(.title2.bold())
            Text("次の内容で、この Mac の aikicker を置き換えます。").foregroundStyle(.secondary)
            GlassCard { BundleSummary(bundle: bundle, replacing: true) }
            if let c = bundle.config {
                let problems = c.problems(orgIdFallback: (bundle.secrets.isEmpty ? model.savedSecrets : bundle.secrets)[SecretKey.devinOrgId.rawValue])
                if !problems.isEmpty { ProblemList(problems: problems) }
            }
            if model.hasUnsavedChanges {
                Label("編集中の未保存の変更は破棄されます", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            if model.isWatching {
                Label("監視は続けたまま、次のチェックから新しい内容を使います", systemImage: "info.circle").font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("キャンセル") { dismiss() }.buttonStyle(.glass).keyboardShortcut(.cancelAction)
                Button("置き換える") {
                    onApply()
                    dismiss()
                }
                .buttonStyle(.glassProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 540)
    }
}

extension View {
    /// Attach the import / export panels driven by `controller`.
    func importExport(_ controller: ImportExportController, model: AppModel) -> some View {
        @Bindable var c = controller
        return self
            .fileImporter(isPresented: $c.showImporter, allowedContentTypes: [.yaml, .plainText, .data]) {
                controller.handleImport($0, model)
            }
            .fileDialogMessage("aikicker でエクスポートしたファイルを選んでください")
            .fileExporter(isPresented: $c.showExporter, document: controller.exportDocument, contentType: .yaml,
                          defaultFilename: "aikicker-\(Date().formatted(.iso8601.year().month().day())).yaml") { result in
                switch result {
                case .success(let url): model.banner = .init(text: "エクスポートしました: \(url.lastPathComponent)（API キーを含みます）")
                case .failure(let e): controller.error = e.localizedDescription
                }
            }
            .sheet(item: $c.pending) { p in
                ImportPreview(bundle: p.bundle) { model.applyImport(p.bundle) }
            }
            .alert("インポート／エクスポートできません", isPresented: Binding(get: { controller.error != nil }, set: { if !$0 { controller.error = nil } })) {
                Button("OK") { controller.error = nil }
            } message: {
                Text(controller.error ?? "")
            }
    }
}
