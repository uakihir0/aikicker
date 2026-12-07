import AikickerCore
import SwiftUI

@main
struct AikickerApp: App {
    @State private var model = AppModel()
    @State private var io = ImportExportController()

    var body: some Scene {
        Window("aikicker", id: "main") {
            ContentView()
                .environment(model)
                .environment(io)
                .frame(minWidth: 900, minHeight: 600)
        }
        .defaultSize(width: 1180, height: 780)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(after: .newItem) {
                Button("すべてをインポート…") { io.showImporter = true }
                    .keyboardShortcut("i", modifiers: [.command, .shift])
                Button("すべてをエクスポート…") { io.beginExport(model) }
                    .keyboardShortcut("e", modifiers: [.command, .shift])
            }
            CommandGroup(replacing: .saveItem) {
                Button("保存") { model.save() }
                    .keyboardShortcut("s")
                    .disabled(!model.hasUnsavedChanges)
                Button("変更を元に戻す") { model.revert() }
                    .disabled(!model.hasUnsavedChanges)
            }
            CommandMenu("監視") {
                Button(model.isWatching ? "監視を停止" : "監視を開始") {
                    model.isWatching ? model.stopWatching() : model.startWatching()
                }
                .keyboardShortcut("w", modifiers: [.command, .option])
                Button("今すぐ実行") { model.runNow() }
                    .keyboardShortcut("r")
                    .disabled(model.isTicking)
                Toggle("ドライラン", isOn: $model.prefs.dryRun)
            }
        }

        MenuBarExtra {
            MenuBarView()
                .environment(model)
        } label: {
            Image(systemName: model.rows.contains(where: \.needsAttention) ? "bolt.trianglebadge.exclamationmark.fill"
                  : model.isWatching ? "bolt.horizontal.circle.fill" : "bolt.horizontal.circle")
        }
        .menuBarExtraStyle(.window)
    }
}
