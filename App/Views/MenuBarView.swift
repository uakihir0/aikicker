import AikickerCore
import SwiftUI

struct MenuBarView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Circle().fill((model.isWatching ? Color.green : Color.gray).gradient).frame(width: 10, height: 10)
                Text(model.isTicking ? "チェック中…" : model.isWatching ? "監視中" : "停止中").font(.headline)
                Spacer()
                if let next = model.nextTickAt, model.isWatching {
                    Text(next, style: .timer).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            if !model.savedProblems.isEmpty {
                Label(model.savedProblems[0], systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange).lineLimit(2)
            }
            VStack(spacing: 6) {
                ForEach(model.rows) { row in
                    HStack(spacing: 8) {
                        let s = Present.session(row.outcome?.session)
                        Image(systemName: s.symbol).foregroundStyle(s.color).frame(width: 18)
                        Text(row.name).font(.callout.weight(.medium))
                        Spacer()
                        Text(Present.action(row.outcome?.action).label).font(.caption).foregroundStyle(row.needsAttention ? .red : .secondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .glassEffect(.regular, in: .rect(cornerRadius: 10))
                }
                if model.rows.isEmpty { Text("まだターゲットがありません").font(.callout).foregroundStyle(.secondary) }
            }
            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                    Button { model.runNow() } label: { Label("今すぐ実行", systemImage: "arrow.clockwise") }
                        .buttonStyle(.glass).disabled(model.isTicking)
                    Button {
                        model.isWatching ? model.stopWatching() : model.startWatching()
                    } label: {
                        Label(model.isWatching ? "停止" : "開始", systemImage: model.isWatching ? "stop.fill" : "play.fill")
                    }
                    .buttonStyle(.glassProminent)
                    Spacer()
                }
            }
            Divider()
            HStack {
                Button("ウインドウを開く") {
                    openWindow(id: "main")
                    NSApp.activate()
                }
                Spacer()
                Button("終了") { NSApp.terminate(nil) }
            }
            .buttonStyle(.borderless)
        }
        .padding(14)
        .frame(width: 320)
    }
}
