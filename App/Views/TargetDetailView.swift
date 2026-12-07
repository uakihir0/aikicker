import AikickerCore
import SwiftUI

struct TargetDetailView: View {
    var name: String
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var message = ""
    @State private var sending = false

    var body: some View {
        let row = model.rows.first { $0.name == name }
        let o = row?.outcome
        let ts = row?.state
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    GlassCard {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                StatusPill(style: Present.session(o?.session))
                                StatusPill(style: Present.action(o?.action))
                                Spacer()
                                if let o { Text(o.at.formatted(date: .abbreviated, time: .standard)).font(.caption).foregroundStyle(.secondary) }
                            }
                            Text(o?.reason ?? "未チェック").font(.body).textSelection(.enabled)
                            if let s = o?.session {
                                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 4) {
                                    GridRow { Text("セッション").foregroundStyle(.secondary); Text(s.title ?? "-") }
                                    GridRow { Text("ID").foregroundStyle(.secondary); Text(s.id).font(.callout.monospaced()).textSelection(.enabled) }
                                    GridRow { Text("状態").foregroundStyle(.secondary); Text("\(s.status) / \(s.statusDetail ?? "-")").font(.callout.monospaced()) }
                                    GridRow { Text("PR").foregroundStyle(.secondary); Text("\(s.pullRequests) 件") }
                                    GridRow { Text("ACU").foregroundStyle(.secondary); Text(String(format: "%.1f", s.acusConsumed)) }
                                    if let repos = o?.repos, !repos.isEmpty {
                                        GridRow { Text("リポジトリ").foregroundStyle(.secondary); Text(repos.joined(separator: ", ")) }
                                    }
                                }
                                .font(.callout)
                            }
                        }
                    }

                    if let ts {
                        GlassCard {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("記録").font(.headline)
                                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 4) {
                                    GridRow { Text("起こした回数").foregroundStyle(.secondary); Text("\(ts.kicks)") }
                                    GridRow { Text("前回起こした").foregroundStyle(.secondary); Text(dateText(ts.lastKickAt)) }
                                    GridRow { Text("前回のチェック").foregroundStyle(.secondary); Text(dateText(ts.lastCheckedAt)) }
                                    if let done = ts.doneAt {
                                        GridRow { Text("完了").foregroundStyle(.secondary); Text("\(dateText(done))\(ts.doneBy == .human ? "（手動）" : "")") }
                                    }
                                    if let esc = ts.escalation {
                                        GridRow { Text("対応待ち").foregroundStyle(.secondary); Text(esc.reason).foregroundStyle(.red) }
                                    }
                                }
                                .font(.callout)
                            }
                        }
                    }

                    if let checks = o?.checks, !checks.isEmpty {
                        GlassCard {
                            VStack(alignment: .leading, spacing: 10) {
                                Text("チェック").font(.headline)
                                ForEach(checks, id: \.self) { c in
                                    let (symbol, color) = Present.check(c.passed)
                                    HStack(alignment: .top, spacing: 10) {
                                        Image(systemName: symbol).foregroundStyle(color)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(c.label).font(.callout.weight(.semibold))
                                            Text(c.detail).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                                        }
                                    }
                                }
                            }
                        }
                    }

                    if let sid = o?.session?.id ?? ts?.sessionId {
                        GlassCard {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("メッセージを送る").font(.headline)
                                TextEditor(text: $message)
                                    .font(.body)
                                    .frame(minHeight: 80)
                                    .scrollContentBackground(.hidden)
                                    .padding(6)
                                    .background(.background.opacity(0.5), in: .rect(cornerRadius: 10))
                                HStack {
                                    Spacer()
                                    Button {
                                        sending = true
                                        Task {
                                            if await model.sendMessage(sessionId: sid, target: name, text: message) { message = "" }
                                            sending = false
                                        }
                                    } label: {
                                        Label("送信", systemImage: "paperplane.fill")
                                    }
                                    .buttonStyle(.glassProminent)
                                    .disabled(message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || sending)
                                }
                            }
                        }
                    }
                }
                .padding(20)
            }
            .pageBackground()
            .navigationTitle(name)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("閉じる") { dismiss() }
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    if let url = o?.session.flatMap({ URL(string: $0.url) }) {
                        Button { openURL(url) } label: { Label("Devin で開く", systemImage: "arrow.up.forward.app") }
                    }
                    Button { model.runNow(only: [name]) } label: { Label("チェック", systemImage: "arrow.clockwise") }
                        .disabled(model.isTicking)
                    Menu {
                        if ts?.paused == true {
                            Button("再開") { model.setPaused(name, false) }
                        } else {
                            Button("一時停止") { model.setPaused(name, true) }
                        }
                        if ts?.escalation != nil {
                            Button("対応済みにする") { model.resolveEscalation(name) }
                        }
                        if ts?.doneAt != nil {
                            Button("監視を再開") { model.reopen(name) }
                        } else {
                            Button("完了にする") { model.markDone(name) }
                        }
                        Divider()
                        Button("記録をリセット", role: .destructive) { model.resetState(name) }
                    } label: {
                        Label("操作", systemImage: "ellipsis.circle")
                    }
                }
            }
        }
    }

    private func dateText(_ iso: String?) -> String {
        guard let iso, let d = Date(iso: iso) else { return "-" }
        return d.formatted(date: .abbreviated, time: .shortened)
    }
}
