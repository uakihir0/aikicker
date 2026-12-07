import AikickerCore
import SwiftUI

// MARK: - Status presentation

struct StatusStyle {
    var label: String
    var color: Color
    var symbol: String
}

enum Present {
    static func session(_ s: SessionSnapshot?) -> StatusStyle {
        guard let s else { return StatusStyle(label: "セッションなし", color: .gray, symbol: "questionmark.circle") }
        let d = s.statusDetail ?? ""
        switch (s.status, d) {
        case ("running", "working"), ("running", ""): return StatusStyle(label: "作業中", color: .green, symbol: "hammer.fill")
        case ("running", "finished"): return StatusStyle(label: "完了報告", color: .blue, symbol: "flag.checkered")
        case ("running", "waiting_for_user"): return StatusStyle(label: "返答待ち", color: .orange, symbol: "bubble.left.and.exclamationmark.bubble.right.fill")
        case ("running", "waiting_for_approval"): return StatusStyle(label: "承認待ち", color: .orange, symbol: "hand.raised.fill")
        case ("suspended", "user_request"): return StatusStyle(label: "休止（手動）", color: .purple, symbol: "moon.zzz.fill")
        case ("suspended", _): return StatusStyle(label: "休止中", color: .indigo, symbol: "moon.zzz.fill")
        case ("exit", _), ("error", _): return StatusStyle(label: "終了", color: .red, symbol: "xmark.octagon.fill")
        case ("new", _), ("claimed", _), ("resuming", _): return StatusStyle(label: "起動中", color: .teal, symbol: "arrow.clockwise.circle.fill")
        default: return StatusStyle(label: s.status, color: .gray, symbol: "circle.dashed")
        }
    }

    /// The outcome's action; in a dry run nothing was sent, so say what *would* have happened.
    static func action(_ o: TargetOutcome?) -> StatusStyle {
        guard let o, o.dryRun else { return action(o?.action) }
        switch o.action {
        case .kick: return StatusStyle(label: "起こす予定", color: .orange, symbol: "bolt")
        case .escalate: return StatusStyle(label: "知らせる予定", color: .orange, symbol: "exclamationmark.triangle")
        case .create: return StatusStyle(label: "作成予定", color: .orange, symbol: "plus.circle")
        default: return action(o.action)
        }
    }

    static func action(_ a: ActionKind?) -> StatusStyle {
        switch a {
        case .kick: StatusStyle(label: "起こした", color: .yellow, symbol: "bolt.fill")
        case .wait: StatusStyle(label: "待機", color: .secondary, symbol: "eye.fill")
        case .done: StatusStyle(label: "達成", color: .green, symbol: "checkmark.seal.fill")
        case .escalate: StatusStyle(label: "要対応", color: .red, symbol: "exclamationmark.triangle.fill")
        case .error: StatusStyle(label: "エラー", color: .red, symbol: "xmark.circle.fill")
        case .skip: StatusStyle(label: "スキップ", color: .gray, symbol: "forward.fill")
        case .forward: StatusStyle(label: "転送", color: .blue, symbol: "arrowshape.turn.up.right.fill")
        case .create: StatusStyle(label: "作成", color: .mint, symbol: "plus.circle.fill")
        case .triage: StatusStyle(label: "判定中", color: .orange, symbol: "questionmark.bubble.fill")
        case nil: StatusStyle(label: "未チェック", color: .gray, symbol: "clock")
        }
    }

    static func check(_ passed: Bool?) -> (String, Color) {
        switch passed {
        case true: ("checkmark.circle.fill", .green)
        case false: ("xmark.circle.fill", .red)
        default: ("minus.circle", .secondary)
        }
    }
}

// MARK: - Glass building blocks

/// Soft, slowly shifting backdrop so the glass has something to refract.
struct AppBackground: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 15)) { context in
            let t = Float(context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 120) / 120 * 2 * .pi)
            let dx = 0.08 * sin(t), dy = 0.08 * cos(t)
            MeshGradient(
                width: 3, height: 3,
                points: [
                    [0, 0], [0.5, 0], [1, 0],
                    [0, 0.5], [0.5 + dx, 0.5 + dy], [1, 0.5],
                    [0, 1], [0.5, 1], [1, 1],
                ],
                colors: palette
            )
        }
        .ignoresSafeArea()
    }

    private var palette: [Color] {
        scheme == .dark
            ? [.init(red: 0.06, green: 0.08, blue: 0.16), .init(red: 0.10, green: 0.10, blue: 0.24), .init(red: 0.05, green: 0.12, blue: 0.18),
               .init(red: 0.12, green: 0.08, blue: 0.22), .init(red: 0.16, green: 0.12, blue: 0.30), .init(red: 0.06, green: 0.16, blue: 0.22),
               .init(red: 0.05, green: 0.06, blue: 0.12), .init(red: 0.10, green: 0.07, blue: 0.18), .init(red: 0.04, green: 0.10, blue: 0.14)]
            : [.init(red: 0.86, green: 0.90, blue: 1.00), .init(red: 0.93, green: 0.88, blue: 1.00), .init(red: 0.84, green: 0.95, blue: 0.98),
               .init(red: 0.95, green: 0.90, blue: 0.98), .init(red: 0.98, green: 0.95, blue: 1.00), .init(red: 0.86, green: 0.96, blue: 0.94),
               .init(red: 0.90, green: 0.92, blue: 1.00), .init(red: 0.97, green: 0.91, blue: 0.95), .init(red: 0.88, green: 0.94, blue: 1.00)]
    }
}

struct GlassCard<Content: View>: View {
    var cornerRadius: CGFloat = 22
    var tint: Color?
    var interactive = false
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassEffect(glass, in: .rect(cornerRadius: cornerRadius))
    }

    private var glass: Glass {
        var g = Glass.regular
        if let tint { g = g.tint(tint.opacity(0.18)) }
        if interactive { g = g.interactive() }
        return g
    }
}

struct StatusPill: View {
    var style: StatusStyle
    var compact = false

    var body: some View {
        Label(style.label, systemImage: style.symbol)
            .font(compact ? .caption.weight(.semibold) : .callout.weight(.semibold))
            .labelStyle(.titleAndIcon)
            .foregroundStyle(style.color == .secondary ? Color.primary : style.color)
            .padding(.horizontal, compact ? 8 : 11)
            .padding(.vertical, compact ? 3 : 5)
            .glassEffect(.regular.tint(style.color.opacity(0.22)), in: .capsule)
    }
}

struct RepoChip: View {
    var repo: String
    var body: some View {
        Text(repo)
            .font(.caption.monospaced())
            .lineLimit(1)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(.quaternary.opacity(0.6), in: .capsule)
    }
}

struct SectionHeader: View {
    var title: String
    var subtitle: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.title2.bold())
            if let subtitle { Text(subtitle).font(.callout).foregroundStyle(.secondary) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Floating bar shown while there are unsaved changes.
struct SaveBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if model.hasUnsavedChanges {
            let problems = model.draftProblems
            HStack(spacing: 12) {
                Image(systemName: problems.isEmpty ? "pencil.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(problems.isEmpty ? Color.accentColor : .orange)
                    .font(.title3)
                VStack(alignment: .leading, spacing: 1) {
                    Text("未保存の変更").font(.callout.weight(.semibold))
                    if let first = problems.first {
                        Text(problems.count > 1 ? "\(first)（ほか \(problems.count - 1) 件）" : first)
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 12)
                Button("元に戻す") { model.revert() }
                    .buttonStyle(.glass)
                Button("保存") { model.save() }
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut("s", modifiers: .command)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .glassEffect(.regular, in: .capsule)
            .padding(.horizontal, 24)
            .padding(.bottom, 16)
            .frame(maxWidth: 720)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

struct ProblemList: View {
    var problems: [String]
    var body: some View {
        if !problems.isEmpty {
            GlassCard(tint: .orange) {
                VStack(alignment: .leading, spacing: 6) {
                    Label("設定に問題があります", systemImage: "exclamationmark.triangle.fill")
                        .font(.headline).foregroundStyle(.orange)
                    ForEach(problems, id: \.self) { p in
                        Text("• \(p)").font(.callout).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }
}

// MARK: - Editing helpers

extension Binding where Value == String? {
    /// Treat nil as "" and store "" as nil.
    var orEmpty: Binding<String> {
        Binding<String>(get: { wrappedValue ?? "" }, set: { wrappedValue = $0.isEmpty ? nil : $0 })
    }
}

extension Binding where Value == [String]? {
    var orEmpty: Binding<[String]> {
        Binding<[String]>(get: { wrappedValue ?? [] }, set: { wrappedValue = $0.isEmpty ? nil : $0 })
    }
}

extension Binding where Value == Int? {
    var asText: Binding<String> {
        Binding<String>(get: { wrappedValue.map(String.init) ?? "" }, set: { wrappedValue = Int($0.trimmingCharacters(in: .whitespaces)) })
    }
}

/// Editable list of short strings shown as chips (repos, tags, user IDs, check names).
struct TokenListEditor: View {
    var title: String
    @Binding var tokens: [String]
    var placeholder: String
    var validate: (String) -> Bool = { _ in true }
    @State private var draft = ""

    var body: some View {
        LabeledContent(title) {
            VStack(alignment: .trailing, spacing: 6) {
                if !tokens.isEmpty {
                    FlowLayout(spacing: 6) {
                        ForEach(Array(tokens.enumerated()), id: \.offset) { i, token in
                            HStack(spacing: 4) {
                                Text(token).font(.callout.monospaced())
                                    .foregroundStyle(validate(token) ? Color.primary : .red)
                                Button {
                                    tokens.remove(at: i)
                                } label: {
                                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .glassEffect(.regular, in: .capsule)
                        }
                    }
                }
                HStack {
                    TextField("", text: $draft, prompt: Text(placeholder))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(add)
                    Button("追加", action: add).disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }

    private func add() {
        let parts = draft.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init).filter { !$0.isEmpty }
        for p in parts where !tokens.contains(p) { tokens.append(p) }
        draft = ""
    }
}

/// Lays out children left-to-right, wrapping lines.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, lineHeight: CGFloat = 0, maxX: CGFloat = 0
        for s in subviews {
            let size = s.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > width {
                x = 0
                y += lineHeight + spacing
                lineHeight = 0
            }
            x += size.width + spacing
            maxX = max(maxX, x - spacing)
            lineHeight = max(lineHeight, size.height)
        }
        return CGSize(width: min(maxX, width), height: y + lineHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, lineHeight: CGFloat = 0
        for s in subviews {
            let size = s.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX
                y += lineHeight + spacing
                lineHeight = 0
            }
            s.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
    }
}

/// Policy fields that can be overridden one by one; unset fields show the inherited value.
struct PolicyOverrideEditor: View {
    @Binding var policy: PolicyOverride
    var inherited: Policy
    var allowCreate = true

    var body: some View {
        Group {
            OverrideRow(title: "止めない（keepAlive）", help: "完了後も、人が止めても起こし続ける",
                        value: $policy.keepAlive, inherited: inherited.keepAlive) { $0 ? "オン" : "オフ" } editor: { b in
                Toggle("", isOn: b).labelsHidden().toggleStyle(.switch)
            }
            OverrideRow(title: "停滞とみなす時間", help: "作業中のまま動きがない時間",
                        value: $policy.stallMinutes, inherited: inherited.stallMinutes, format: formatMinutes) { b in
                MinutesField(value: b)
            }
            OverrideRow(title: "起こす間隔", help: "返事がないときに次に起こすまで",
                        value: $policy.kickCooldownMinutes, inherited: inherited.kickCooldownMinutes, format: formatMinutes) { b in
                MinutesField(value: b)
            }
            OverrideRow(title: "起こす上限", help: "超えたら人に知らせる",
                        value: $policy.maxKicks, inherited: inherited.maxKicks) { "\($0) 回" } editor: { b in
                Stepper("\(b.wrappedValue) 回", value: b, in: 0...100)
            }
            OverrideRow(title: "セッション終了時", help: "",
                        value: $policy.onSessionEnded, inherited: inherited.onSessionEnded, format: Self.endedLabel) { b in
                Picker("", selection: b) {
                    Text("人に知らせる").tag(SessionEndedAction.escalate)
                    if allowCreate { Text("新しく作る").tag(SessionEndedAction.create) }
                }
                .labelsHidden()
                .fixedSize()
            }
            if allowCreate {
                OverrideRow(title: "作成の上限", help: "",
                            value: $policy.maxSessions, inherited: inherited.maxSessions) { "\($0) 個" } editor: { b in
                    Stepper("\(b.wrappedValue) 個", value: b, in: 0...50)
                }
            }
        }
    }

    static func endedLabel(_ a: SessionEndedAction) -> String { a == .create ? "新しく作る" : "人に知らせる" }
}

struct OverrideRow<V: Equatable, Editor: View>: View {
    var title: String
    var help: String
    @Binding var value: V?
    var inherited: V
    var format: (V) -> String
    @ViewBuilder var editor: (Binding<V>) -> Editor

    var body: some View {
        LabeledContent {
            HStack(spacing: 12) {
                Spacer(minLength: 0)
                if value != nil {
                    editor(Binding(get: { value ?? inherited }, set: { value = $0 }))
                        .fixedSize()
                } else {
                    Text("\(format(inherited))（既定）").foregroundStyle(.secondary)
                }
                Toggle("上書き", isOn: Binding(get: { value != nil }, set: { value = $0 ? inherited : nil }))
                    .toggleStyle(.checkbox)
                    .help("既定のポリシーを上書きする")
            }
        } label: {
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                if !help.isEmpty { Text(help).font(.caption).foregroundStyle(.secondary) }
            }
        }
    }
}

struct MinutesField: View {
    @Binding var value: Double
    var body: some View {
        HStack(spacing: 4) {
            TextField("", value: $value, format: .number)
                .textFieldStyle(.roundedBorder)
                .frame(width: 70)
            Text("分").foregroundStyle(.secondary)
        }
    }
}

struct EmptyStateView: View {
    var title: String
    var symbol: String
    var message: String
    var body: some View {
        ContentUnavailableView(title, systemImage: symbol, description: Text(message))
    }
}

extension View {
    /// Standard page scaffold: glass-friendly background, scroll and the floating save bar.
    func pageBackground() -> some View {
        background(AppBackground())
    }
}
