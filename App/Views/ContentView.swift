import AikickerCore
import SwiftUI

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @Environment(ImportExportController.self) private var io

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            List(selection: $model.selection) {
                Section {
                    ForEach([SidebarItem.overview]) { item in sidebarRow(item) }
                }
                Section {
                    ForEach([SidebarItem.watchList, .settings, .transfer, .activity]) { item in sidebarRow(item) }
                }
            }
            .navigationSplitViewColumnWidth(min: 190, ideal: 210)
        } detail: {
            Group {
                if !model.hasConfigFile && model.config == AikickerConfig() {
                    WelcomeView()
                } else {
                    switch model.selection ?? .overview {
                    case .overview: OverviewView()
                    case .watchList: WatchListView()
                    case .settings: SettingsView()
                    case .transfer: TransferView()
                    case .activity: ActivityView()
                    }
                }
            }
            .overlay(alignment: .top) { BannerView() }
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button { io.showImporter = true } label: { Label("インポート", systemImage: "square.and.arrow.down") }
                    .help("インポート")
                Button { io.beginExport(model) } label: { Label("エクスポート", systemImage: "square.and.arrow.up") }
                    .help("エクスポート")
            }
            ToolbarSpacer(.fixed, placement: .primaryAction)
            ToolbarItem(placement: .primaryAction) {
                Button {
                    model.isWatching ? model.stopWatching() : model.startWatching()
                } label: {
                    Label(model.isWatching ? "停止" : "監視を開始", systemImage: model.isWatching ? "stop.fill" : "play.fill")
                }
                .help(model.isWatching ? "停止" : "監視を開始")
            }
        }
        .importExport(io, model: model)
        .animation(.smooth, value: model.hasUnsavedChanges)
    }

    @ViewBuilder
    private func sidebarRow(_ item: SidebarItem) -> some View {
        Label(item.title, systemImage: item.symbol)
            .badge(badge(item))
            .tag(item)
    }

    private func badge(_ item: SidebarItem) -> Int {
        switch item {
        case .overview: model.rows.filter(\.needsAttention).count
        case .watchList: model.config.targets.count + model.config.discover.count
        default: 0
        }
    }
}

struct BannerView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let b = model.banner {
            Label(b.text, systemImage: b.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .font(.callout.weight(.medium))
                .foregroundStyle(b.isError ? .red : .primary)
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
                .glassEffect(.regular.tint((b.isError ? Color.red : Color.green).opacity(0.15)), in: .capsule)
                .padding(.top, 10)
                .transition(.move(edge: .top).combined(with: .opacity))
                .task(id: b.id) {
                    try? await Task.sleep(for: .seconds(b.isError ? 8 : 3.5))
                    withAnimation { if model.banner?.id == b.id { model.banner = nil } }
                }
                .onTapGesture { withAnimation { model.banner = nil } }
        }
    }
}

struct WelcomeView: View {
    @Environment(AppModel.self) private var model
    @Environment(ImportExportController.self) private var io

    var body: some View {
        VStack(spacing: 28) {
            Image(systemName: "bolt.horizontal.circle.fill")
                .font(.system(size: 72))
                .foregroundStyle(.tint)
                .padding(24)
                .glassEffect(.regular, in: .circle)
            VStack(spacing: 8) {
                Text("aikicker へようこそ").font(.largeTitle.bold())
                Text("Devin のセッションを見張り、止まっていたら起こします")
                    .font(.title3).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            GlassEffectContainer(spacing: 16) {
                HStack(spacing: 16) {
                    choice("square.and.arrow.down", "インポート", "エクスポートしたファイルから復元") {
                        io.showImporter = true
                    }
                    choice("sparkles", "新しく作る", "[yolo] のルールから始める") {
                        var c = AikickerConfig()
                        var keep = PolicyOverride()
                        keep.keepAlive = true
                        c.defaults.policy = keep
                        c.discover = [DiscoverRuleConfig(titlePrefix: "[yolo]")]
                        model.config = c
                        model.selection = .settings
                    }
                }
            }
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .pageBackground()
    }

    private func choice(_ symbol: String, _ title: String, _ detail: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 10) {
                Image(systemName: symbol).font(.largeTitle)
                Text(title).font(.headline)
                Text(detail).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            .frame(width: 240, height: 170)
            .contentShape(.rect(cornerRadius: 24))
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 24))
    }
}
