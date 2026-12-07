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
                row("slider.horizontal.3", "設定", "ルール \(c.discover.count) · ターゲット \(c.targets.count) · \(c.llm.model)\(c.notify.discord != nil ? " · Discord" : "")")
            } else {
                row("slider.horizontal.3", "設定", replacing ? "なし（変更しない）" : "なし", missing: true)
            }
            let keys = SecretKey.allCases.map(\.rawValue).filter { bundle.secrets[$0].nonEmpty != nil }
                + bundle.secrets.keys.filter { k in !SecretKey.allCases.contains { $0.rawValue == k } }.sorted()
            if keys.isEmpty {
                row("key.fill", "API キー", replacing ? "なし（変更しない）" : "未設定", missing: true)
            } else {
                row("key.fill", "API キー \(keys.count) 件", keys.joined(separator: ", "))
            }
            if let st = bundle.state, !st.targets.isEmpty {
                row("clock.arrow.circlepath", "状態", "\(st.targets.count) 件の記録")
            } else {
                row("clock.arrow.circlepath", "状態", replacing ? "なし（変更しない）" : "なし", missing: true)
            }
            if let a = bundle.app {
                row("gearshape", "アプリの設定", "確認 \(formatMinutes(a.intervalMinutes))ごと\(a.dryRun ? " · ドライラン" : "")")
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
                SectionHeader(title: "移行", subtitle: "設定・API キー・状態を 1 つのファイルで別の Mac に移せます")
                GlassEffectContainer(spacing: 20) {
                    HStack(alignment: .top, spacing: 20) {
                        panel(
                            symbol: "square.and.arrow.up",
                            title: "エクスポート",
                            message: "この Mac の内容をすべて書き出します",
                            bundle: SettingsBundle(config: model.savedConfig, secrets: model.savedSecrets, app: model.prefs, state: model.state),
                            replacing: false
                        ) {
                            Label("API キーがそのまま含まれます", systemImage: "exclamationmark.shield.fill")
                                .font(.caption).foregroundStyle(.orange)
                            Button { io.beginExport(model) } label: {
                                Label("エクスポート…", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.glassProminent)
                            .controlSize(.large)
                        }
                        panel(
                            symbol: "square.and.arrow.down",
                            title: "インポート",
                            message: "ファイルの内容ですべて置き換えます",
                            bundle: nil,
                            replacing: true
                        ) {
                            Button { io.showImporter = true } label: {
                                Label("インポート…", systemImage: "square.and.arrow.down").frame(maxWidth: .infinity)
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
                    Text("設定 · API キー · 状態 · アプリの設定").font(.callout)
                    Text("ファイルにない項目はそのまま残ります").font(.caption).foregroundStyle(.secondary)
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
            Label("インポート", systemImage: "square.and.arrow.down").font(.title2.bold())
            Text("次の内容で置き換えます").foregroundStyle(.secondary)
            GlassCard { BundleSummary(bundle: bundle, replacing: true) }
            if let c = bundle.config {
                let problems = c.problems(orgIdFallback: (bundle.secrets.isEmpty ? model.savedSecrets : bundle.secrets)[SecretKey.devinOrgId.rawValue])
                if !problems.isEmpty { ProblemList(problems: problems) }
            }
            if model.hasUnsavedChanges {
                Label("未保存の変更は破棄されます", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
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
            .fileDialogMessage("エクスポートしたファイルを選んでください")
            .fileExporter(isPresented: $c.showExporter, document: controller.exportDocument, contentType: .yaml,
                          defaultFilename: "aikicker-\(Date().formatted(.iso8601.year().month().day())).yaml") { result in
                switch result {
                case .success(let url): model.banner = .init(text: "\(url.lastPathComponent) に書き出しました")
                case .failure(let e): controller.error = e.localizedDescription
                }
            }
            .sheet(item: $c.pending) { p in
                ImportPreview(bundle: p.bundle) { model.applyImport(p.bundle) }
            }
            .alert("移行できません", isPresented: Binding(get: { controller.error != nil }, set: { if !$0 { controller.error = nil } })) {
                Button("OK") { controller.error = nil }
            } message: {
                Text(controller.error ?? "")
            }
    }
}
