import AikickerCore
import SwiftUI

struct OverviewView: View {
    @Environment(AppModel.self) private var model
    @State private var detail: TargetRow?
    @Namespace private var glassNS

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                WatcherPanel()
                if !model.savedProblems.isEmpty {
                    ProblemList(problems: model.savedProblems)
                }
                if let err = model.discoveryError {
                    GlassCard(tint: .red) {
                        Label("自動検出に失敗: \(err)", systemImage: "sparkle.magnifyingglass")
                            .foregroundStyle(.red)
                    }
                }
                SummaryStrip(rows: model.rows)

                if model.rows.isEmpty {
                    GlassCard {
                        EmptyStateView(
                            title: model.savedConfig.discover.isEmpty ? "監視対象がありません" : "セッションが見つかっていません",
                            symbol: "scope",
                            message: model.savedConfig.discover.isEmpty
                                ? "「監視対象」から追加してください"
                                : "「今すぐ実行」で探します"
                        )
                        .frame(maxWidth: .infinity, minHeight: 220)
                    }
                } else {
                    GlassEffectContainer(spacing: 16) {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 320, maximum: 520), spacing: 16)], spacing: 16) {
                            ForEach(model.rows) { row in
                                TargetCard(row: row)
                                    .glassEffectID(row.id, in: glassNS)
                                    .onTapGesture { detail = row }
                            }
                        }
                    }
                }
            }
            .padding(24)
            .animation(.smooth, value: model.rows)
        }
        .pageBackground()
        .sheet(item: $detail) { row in
            TargetDetailView(name: row.name)
                .frame(minWidth: 640, minHeight: 560)
        }
        .navigationTitle("モニター")
    }
}

/// Watcher status, countdown and the main controls.
struct WatcherPanel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        GlassEffectContainer(spacing: 12) {
            HStack(alignment: .center, spacing: 18) {
                StatusOrb(active: model.isWatching, busy: model.isTicking)
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.isTicking ? "チェック中…" : model.isWatching ? "監視中" : "停止中")
                        .font(.title.bold())
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        Text(statusLine).font(.callout).foregroundStyle(.secondary).monospacedDigit()
                    }
                    .help("確認の頻度は設定で変更できます")
                }
                Spacer()
                HStack(spacing: 10) {
                    // Same size and shape for all three; prominent (filled) means "on".
                    if model.prefs.dryRun {
                        panelButton("ドライラン", "testtube.2") { model.prefs.dryRun = false }
                            .buttonStyle(.glassProminent)
                            .tint(.orange)
                            .help("ドライラン中: Devin には送りません。押すとオフ")
                    } else {
                        panelButton("ドライラン", "testtube.2") { model.prefs.dryRun = true }
                            .buttonStyle(.glass)
                            .help("Devin に送らず、判断だけ行います")
                    }

                    panelButton("今すぐ実行", "arrow.clockwise") { model.runNow() }
                        .buttonStyle(.glass)
                        .disabled(model.isTicking)
                        .keyboardShortcut("r", modifiers: .command)

                    panelButton(model.isWatching ? "停止" : "監視を開始", model.isWatching ? "stop.fill" : "play.fill") {
                        model.isWatching ? model.stopWatching() : model.startWatching()
                    }
                    .buttonStyle(.glassProminent)
                    .tint(model.isWatching ? .red : .accentColor)
                }
                .controlSize(.large)
            }
            .padding(20)
            .glassEffect(.regular.tint((model.isWatching ? Color.green : Color.gray).opacity(0.10)), in: .rect(cornerRadius: 28))
        }
    }

    private func panelButton(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .frame(minWidth: 104)
        }
    }

    private var statusLine: String {
        var parts: [String] = []
        if let next = model.nextTickAt, model.isWatching, !model.isTicking {
            let s = max(0, Int(next.timeIntervalSinceNow))
            parts.append("次回まで \(s / 60):\(String(format: "%02d", s % 60))")
        }
        if let last = model.lastTickAt { parts.append("前回 \(last.formatted(date: .omitted, time: .shortened))") }
        if model.prefs.dryRun { parts.append("ドライラン") }
        if let p = model.lastTickProblem { parts.append("⚠︎ \(p)") }
        return parts.joined(separator: " · ")
    }
}

struct StatusOrb: View {
    var active: Bool
    var busy: Bool
    @State private var pulse = false

    var body: some View {
        ZStack {
            Circle()
                .fill((active ? Color.green : Color.gray).gradient)
                .frame(width: 18, height: 18)
                .shadow(color: active ? .green.opacity(0.8) : .clear, radius: pulse ? 12 : 4)
            if busy {
                ProgressView().controlSize(.small)
                    .frame(width: 44, height: 44)
            }
        }
        .frame(width: 52, height: 52)
        .glassEffect(.regular, in: .circle)
        .onAppear { withAnimation(.easeInOut(duration: 1.4).repeatForever()) { pulse = true } }
    }
}

struct SummaryStrip: View {
    var rows: [TargetRow]

    var body: some View {
        let working = rows.filter { $0.outcome?.session?.status == "running" && ($0.outcome?.session?.statusDetail ?? "working") == "working" }.count
        let kicks = rows.filter { $0.outcome?.action == .kick }
        let kicked = kicks.count
        let dry = kicks.contains { $0.outcome?.dryRun == true }
        let attention = rows.filter(\.needsAttention).count
        let resting = rows.filter { $0.outcome?.session?.status == "suspended" }.count
        HStack(spacing: 10) {
            chip("\(rows.count)", "セッション", "scope", .accentColor)
            chip("\(working)", "作業中", "hammer.fill", .green)
            chip("\(resting)", "休止中", "moon.zzz.fill", .indigo)
            chip("\(kicked)", dry ? "起こす予定" : "起こした", dry ? "bolt" : "bolt.fill", dry ? .orange : .yellow)
            chip("\(attention)", "要対応", "exclamationmark.triangle.fill", attention > 0 ? .red : .secondary)
            Spacer()
        }
    }

    private func chip(_ value: String, _ label: String, _ symbol: String, _ color: Color) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).foregroundStyle(color)
            Text(value).font(.headline.monospacedDigit())
            Text(label).font(.callout).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .glassEffect(.regular, in: .capsule)
    }
}

struct TargetCard: View {
    var row: TargetRow
    @Environment(\.openURL) private var openURL

    /// Actions worth calling out on the card (waiting is the normal case).
    private var notableAction: ActionKind? {
        guard let a = row.outcome?.action, a != .wait else { return nil }
        return a
    }

    var body: some View {
        let o = row.outcome
        GlassCard(tint: row.needsAttention ? .red : nil, interactive: true) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(row.name).font(.title3.bold())
                            if row.discovered {
                                Image(systemName: "sparkles").foregroundStyle(.purple).help("自動検出")
                            }
                            if row.state?.paused == true {
                                Image(systemName: "pause.circle.fill").foregroundStyle(.orange).help("一時停止中")
                            }
                            if !row.enabled {
                                Text("無効").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Text(o?.session?.title ?? o?.session?.id ?? "未チェック")
                            .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    StatusPill(style: Present.session(o?.session), compact: true)
                }

                if let a = notableAction {
                    HStack(spacing: 8) {
                        StatusPill(style: Present.action(o), compact: true)
                        if a == .escalate || a == .error, let reason = o?.reason {
                            Text(reason).font(.callout).lineLimit(2).foregroundStyle(.primary.opacity(0.85))
                        }
                    }
                }

                if let repos = o?.repos, !repos.isEmpty {
                    FlowLayout(spacing: 6) { ForEach(repos, id: \.self) { RepoChip(repo: $0) } }
                }

                HStack(spacing: 14) {
                    if let s = o?.session {
                        Label("\(s.pullRequests)", systemImage: "arrow.triangle.pull").help("PR")
                        Label(s.updatedAt.formatted(.relative(presentation: .named)), systemImage: "clock").help("最終更新")
                    }
                    if let p = row.policy ?? o?.policy {
                        Label(formatMinutes(p.stallMinutes), systemImage: "hourglass").help("この時間動きがなければ起こす")
                        if p.keepAlive { Image(systemName: "infinity").help("止めない（keepAlive）") }
                    }
                    if let k = row.state?.kicks, k > 0 { Label("\(k)", systemImage: "bolt").help("起こした回数") }
                    if row.state?.escalation != nil { Image(systemName: "bell.badge.fill").foregroundStyle(.red).help("対応待ち") }
                    if row.state?.doneAt != nil { Image(systemName: "checkmark.seal.fill").foregroundStyle(.green).help("完了") }
                    Spacer()
                    if let url = o?.session.flatMap({ URL(string: $0.url) }) {
                        Button {
                            openURL(url)
                        } label: {
                            Image(systemName: "arrow.up.forward.app")
                        }
                        .buttonStyle(.glass)
                        .help("Devin で開く")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
        }
        .contentShape(.rect(cornerRadius: 22))
    }
}
