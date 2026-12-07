import AikickerCore
import SwiftUI

struct RuleForm: View {
    @Binding var rule: DiscoverRuleConfig
    @Environment(AppModel.self) private var model

    var body: some View {
        let inherited = Policy().applying(model.config.defaults.policy)
        Form {
            Section {
                TextField("タイトルの先頭", text: $rule.titlePrefix.orEmpty, prompt: Text("[yolo]"))
                TokenListEditor(title: "リポジトリ（いずれか）", tokens: $rule.repos.orEmpty, placeholder: "owner/repo", validate: isValidRepo)
            } header: {
                Text("条件")
            } footer: {
                Text("書いた条件をすべて満たす、アーカイブされていないセッションが対象です。タイトルは大文字小文字を区別します。Devin の API はセッションのリポジトリを返さないので、セッションが作った PR から判定します（PR がまだないセッションはリポジトリ条件に合いません）。")
            }

            Section("ポリシー") {
                PolicyOverrideEditor(policy: $rule.policy, inherited: inherited, allowCreate: false)
            }

            Section {
                MatchPreview(rule: rule)
            } header: {
                HStack {
                    Text("いま一致するセッション")
                    Spacer()
                    if model.isLoadingSessions { ProgressView().controlSize(.small) }
                    Button("更新") { Task { await model.refreshSessions() } }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .task { if model.sessions.isEmpty { await model.refreshSessions() } }
    }
}

struct MatchPreview: View {
    var rule: DiscoverRuleConfig
    @Environment(AppModel.self) private var model

    var body: some View {
        let resolved = DiscoverRule(
            titlePrefix: rule.titlePrefix.flatMap { $0.isEmpty ? nil : $0 },
            repos: rule.repos.flatMap { $0.isEmpty ? nil : $0 },
            policy: Policy()
        )
        if let err = model.sessionsError {
            Label(err, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
        } else if resolved.titlePrefix == nil && resolved.repos == nil {
            Text("条件を入力してください").foregroundStyle(.secondary)
        } else {
            let pinned = Set(model.config.targets.compactMap { $0.devin.sessionId.nonEmpty })
            let hits = model.sessions.filter { matchesRule(resolved, $0) && !pinned.contains($0.sessionId) }
            if hits.isEmpty {
                Text(model.sessions.isEmpty ? "セッション一覧を読み込んでいません" : "一致するセッションはありません（\(model.sessions.count) 件中）")
                    .foregroundStyle(.secondary)
            }
            ForEach(hits) { s in
                let snap = SessionSnapshot(s)
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(s.title ?? s.sessionId).font(.body.weight(.medium))
                        Text(sessionRepos(s).joined(separator: ", ")).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    StatusPill(style: Present.session(snap), compact: true)
                }
            }
        }
    }
}
