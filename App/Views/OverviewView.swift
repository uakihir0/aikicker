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
                        Label("セッションの自動検出に失敗しました: \(err)", systemImage: "sparkle.magnifyingglass")
                            .foregroundStyle(.red)
                    }
                }
                SummaryStrip(rows: model.rows)

                if model.rows.isEmpty {
                    GlassCard {
                        EmptyStateView(
                            title: model.savedConfig.discover.isEmpty ? "監視対象がありません" : "まだセッションが見つかっていません",
                            symbol: "scope",
                            message: model.savedConfig.discover.isEmpty
                                ? "「監視対象」でセッションを指定するか、自動検出のルールを作ってください。"
                                : "「今すぐ実行」で自動検出ルールに合うセッションを探します。"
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
                    .help("全セッションの状態を確認する頻度は「設定 → アプリ」で変えられます。起こすまでの時間はセッションごとのポリシーで決まります。")
                }
                Spacer()
                HStack(spacing: 10) {
                    Toggle(isOn: $model.prefs.dryRun) {
                        Label("ドライラン", systemImage: "testtube.2")
                    }
                    .toggleStyle(.button)
                    .buttonStyle(.glass)
                    .help("判断だけ行い、Devin や Discord には送らず、状態も保存しません")

                    Button {
                        model.runNow()
                    } label: {
                        Label("今すぐ実行", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.glass)
                    .disabled(model.isTicking)
                    .keyboardShortcut("r", modifiers: .command)

                    Button {
                        model.isWatching ? model.stopWatching() : model.startWatching()
                    } label: {
                        Label(model.isWatching ? "停止" : "監視を開始", systemImage: model.isWatching ? "stop.fill" : "play.fill")
                            .frame(minWidth: 96)
                    }
                    .buttonStyle(.glassProminent)
                    .tint(model.isWatching ? .red : .accentColor)
                    .controlSize(.large)
                }
            }
            .padding(20)
            .glassEffect(.regular.tint((model.isWatching ? Color.green : Color.gray).opacity(0.10)), in: .rect(cornerRadius: 28))
        }
    }

    private var statusLine: String {
        var parts: [String] = []
        if let next = model.nextTickAt, model.isWatching, !model.isTicking {
            let s = max(0, Int(next.timeIntervalSinceNow))
            parts.append("次のチェックまで \(s / 60):\(String(format: "%02d", s % 60))")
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
        let kicked = rows.filter { $0.outcome?.action == .kick }.count
        let attention = rows.filter(\.needsAttention).count
        let resting = rows.filter { $0.outcome?.session?.status == "suspended" }.count
        HStack(spacing: 10) {
            chip("\(rows.count)", "ターゲット", "scope", .accentColor)
            chip("\(working)", "作業中", "hammer.fill", .green)
            chip("\(resting)", "休止中", "moon.zzz.fill", .indigo)
            chip("\(kicked)", "今回起こした", "bolt.fill", .yellow)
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

    var body: some View {
        let o = row.outcome
        GlassCard(tint: row.needsAttention ? .red : nil, interactive: true) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(row.name).font(.title3.bold())
                            if row.discovered {
                                Image(systemName: "sparkles").foregroundStyle(.purple).help("自動検出したセッション")
                            }
                            if row.state?.paused == true {
                                Image(systemName: "pause.circle.fill").foregroundStyle(.orange).help("一時停止中")
                            }
                            if !row.enabled {
                                Text("無効").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Text(o?.session?.title ?? o?.session?.id ?? "セッション未確認")
                            .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    StatusPill(style: Present.session(o?.session), compact: true)
                }

                HStack(spacing: 8) {
                    StatusPill(style: Present.action(o?.action), compact: true)
                    Text(o?.reason ?? "まだチェックしていません")
                        .font(.callout)
                        .lineLimit(2)
                        .foregroundStyle(.primary.opacity(0.85))
                }

                if let repos = o?.repos, !repos.isEmpty {
                    FlowLayout(spacing: 6) { ForEach(repos, id: \.self) { RepoChip(repo: $0) } }
                }

                if let p = row.policy ?? o?.policy {
                    HStack(spacing: 12) {
                        Label("\(formatMinutes(p.stallMinutes))動きがなければ起こす", systemImage: "hourglass")
                            .help("作業中のまま活動がない時間がこれを超えたら kick します（停止・休止しているセッションは次のチェックで起こします）")
                        Label("kick は \(formatMinutes(p.kickCooldownMinutes))あける", systemImage: "bolt.badge.clock")
                            .help("Devin が前回の kick に返事をしていない間は、これだけ間をあけます")
                        if p.keepAlive {
                            Label("止めない", systemImage: "infinity").help("keepAlive: 完了しても・人が止めても起こし続けます")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }

                HStack(spacing: 14) {
                    if let s = o?.session {
                        Label("\(s.pullRequests)", systemImage: "arrow.triangle.pull").help("PR の数")
                        Label(s.updatedAt.formatted(.relative(presentation: .named)), systemImage: "clock").help("最終更新")
                    }
                    if let k = row.state?.kicks, k > 0 { Label("\(k)", systemImage: "bolt").help("進展なしの kick 回数") }
                    if row.state?.escalation != nil { Label("エスカレーション中", systemImage: "bell.badge.fill").foregroundStyle(.red) }
                    if row.state?.doneAt != nil { Label("達成済み", systemImage: "checkmark.seal").foregroundStyle(.green) }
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
            }
        }
        .contentShape(.rect(cornerRadius: 22))
    }
}
