import AikickerCore
import SwiftUI

/// What is watched: discover rules (sessions picked by conditions) and targets (sessions picked by ID or tags), in one list.
struct WatchListView: View {
    enum Item: Hashable {
        case rule(UUID)
        case target(UUID)
    }

    @Environment(AppModel.self) private var model
    @State private var selection: Item?

    var body: some View {
        @Bindable var model = model
        HStack(spacing: 0) {
            sidebar
                .frame(width: 260)
                .glassEffect(.regular, in: .rect(cornerRadius: 20))
                .padding([.leading, .vertical], 16)

            Group {
                switch selection {
                case .rule(let id):
                    if let i = model.config.discover.firstIndex(where: { $0.id == id }) {
                        editor(title: "自動検出ルール", symbol: "sparkle.magnifyingglass") {
                            RuleForm(rule: $model.config.discover[i])
                        }
                    }
                case .target(let id):
                    if let i = model.config.targets.firstIndex(where: { $0.id == id }) {
                        editor(title: "ターゲット", symbol: "scope") {
                            TargetForm(target: $model.config.targets[i])
                        }
                    }
                case nil:
                    EmptyStateView(title: "監視対象を選んでください", symbol: "scope",
                                   message: "自動検出ルールは条件に合うセッションをまとめて、ターゲットは ID かタグで指定したセッションを監視します。")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .pageBackground()
        .safeAreaInset(edge: .bottom) { SaveBar() }
        .navigationTitle("監視対象")
        .onAppear { if selection == nil { selection = firstItem } }
        .onDeleteCommand { deleteSelection() }
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            List(selection: $selection) {
                Section("自動検出ルール") {
                    ForEach(model.config.discover) { r in
                        row(
                            title: r.titlePrefix.nonEmpty.map { "「\($0)」で始まる" } ?? "タイトル条件なし",
                            subtitle: (r.repos ?? []).joined(separator: ", ").nonEmpty ?? "リポジトリ条件なし",
                            symbol: "sparkle.magnifyingglass", dimmed: false
                        )
                        .tag(Item.rule(r.id))
                        .contextMenu { Button("削除", role: .destructive) { delete(.rule(r.id)) } }
                    }
                    if model.config.discover.isEmpty { placeholder("ルールはありません") }
                }
                Section("ターゲット") {
                    ForEach(model.config.targets) { t in
                        row(
                            title: t.name.isEmpty ? "（名前なし）" : t.name,
                            subtitle: t.repos.joined(separator: ", ").nonEmpty ?? "リポジトリ未設定",
                            symbol: "scope", dimmed: !t.enabled
                        )
                        .tag(Item.target(t.id))
                        .contextMenu { Button("削除", role: .destructive) { delete(.target(t.id)) } }
                    }
                    .onMove { model.config.targets.move(fromOffsets: $0, toOffset: $1) }
                    if model.config.targets.isEmpty { placeholder("ターゲットはありません") }
                }
            }
            .scrollContentBackground(.hidden)

            Menu {
                Button {
                    let r = DiscoverRuleConfig(titlePrefix: "[yolo]")
                    model.config.discover.append(r)
                    selection = .rule(r.id)
                } label: {
                    Label("自動検出ルール", systemImage: "sparkle.magnifyingglass")
                }
                Button {
                    let t = TargetConfig(name: "target\(model.config.targets.count + 1)")
                    model.config.targets.append(t)
                    selection = .target(t.id)
                } label: {
                    Label("ターゲット", systemImage: "scope")
                }
            } label: {
                Label("追加", systemImage: "plus")
                    .frame(maxWidth: .infinity)
            }
            .menuIndicator(.hidden)
            .buttonStyle(.glass)
            .controlSize(.large)
            .padding(12)
        }
    }

    private func row(title: String, subtitle: String, symbol: String, dimmed: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).foregroundStyle(.tint).frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(.medium)).lineLimit(1)
                Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .opacity(dimmed ? 0.5 : 1)
    }

    private func placeholder(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary).selectionDisabled()
    }

    /// Editor with a header carrying the delete button.
    private func editor<Content: View>(title: String, symbol: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Label(title, systemImage: symbol).font(.headline)
                Spacer()
                Button(role: .destructive) {
                    deleteSelection()
                } label: {
                    Label("削除", systemImage: "trash")
                }
                .buttonStyle(.glass)
                .help("この\(title)を削除（⌫）")
            }
            .padding(.horizontal, 24)
            .padding(.top, 16)
            content()
        }
    }

    private var firstItem: Item? {
        model.config.discover.first.map { .rule($0.id) } ?? model.config.targets.first.map { .target($0.id) }
    }

    private func deleteSelection() {
        if let selection { delete(selection) }
    }

    private func delete(_ item: Item) {
        switch item {
        case .rule(let id): model.config.discover.removeAll { $0.id == id }
        case .target(let id): model.config.targets.removeAll { $0.id == id }
        }
        if selection == item { selection = firstItem }
    }
}
