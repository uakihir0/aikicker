import Foundation

/// Repositories a session works on. Devin's API does not return them, so they are taken
/// from the pull requests the session opened (sorted, de-duplicated).
public func sessionRepos(_ session: DevinSession) -> [String] {
    dedupeRepos(parsePrUrls(session.pullRequests.map(\.prUrl)).map(\.repo)).sorted { $0.lowercased() < $1.lowercased() }
}

public func matchesRule(_ rule: DiscoverRule, _ session: DevinSession) -> Bool {
    matchesRule(rule, title: session.title, repos: sessionRepos(session))
}

/// Same as `matchesRule(_:_:)`, from a session's title and repositories.
public func matchesRule(_ rule: DiscoverRule, title: String?, repos: [String]) -> Bool {
    if let prefix = rule.titlePrefix, !(title ?? "").hasPrefix(prefix) { return false }
    if let wanted = rule.repos {
        let have = Set(repos.map { $0.lowercased() })
        if !wanted.contains(where: { have.contains($0.lowercased()) }) { return false }
    }
    return true
}

/// Turn the sessions matched by `config.discover` into targets. Sessions that a configured
/// target already pins by sessionId are left to that target.
///
/// Target names are stable across ticks: a session keeps the name it has in the state file
/// (the most recently checked entry); a new one is named after its title (without the prefix),
/// falling back to the session ID on collisions.
public func discoverTargets(_ config: ResolvedConfig, sessions: [DevinSession], state: EngineState) -> [Target] {
    if config.discover.isEmpty { return [] }
    let pinned = Set(config.targets.compactMap(\.devin.sessionId))
    var taken = Set(config.targets.map(\.name))

    var matched: [(session: DevinSession, rule: DiscoverRule)] = []
    // Oldest first, so that an older session keeps the plain name on collisions.
    for session in sessions.sorted(by: { $0.createdAt < $1.createdAt }) {
        if session.isArchived || pinned.contains(session.sessionId) { continue }
        if let rule = config.discover.first(where: { matchesRule($0, session) }) { matched.append((session, rule)) }
    }

    // Several state entries may point at one session (e.g. a renamed target): take the most recently used.
    var known: [String: String] = [:]
    let entries = state.targets.sorted { ($0.value.lastCheckedAt ?? "", $1.key) > ($1.value.lastCheckedAt ?? "", $0.key) }
    for (name, ts) in entries {
        if let sid = ts.sessionId, !taken.contains(name), known[sid] == nil { known[sid] = name }
    }
    var names: [String: String] = [:]
    for m in matched {
        if let name = known[m.session.sessionId], !taken.contains(name) {
            names[m.session.sessionId] = name
            taken.insert(name)
        }
    }
    for m in matched where names[m.session.sessionId] == nil {
        let id = m.session.sessionId
        let title = m.session.title ?? ""
        let rest = m.rule.titlePrefix.map { title.hasPrefix($0) ? String(title.dropFirst($0.count)) : title } ?? title
        let slug = slugify(rest)
        let candidates = slug.isEmpty ? [id] : [slug, "\(slug)-\(id.prefix(8))", "\(slug)-\(id)"]
        let name = candidates.first { !taken.contains($0) } ?? id
        names[id] = name
        taken.insert(name)
    }

    return matched.map { m in
        Target(
            name: names[m.session.sessionId]!,
            repos: sessionRepos(m.session),
            devin: ResolvedDevinTarget(sessionId: m.session.sessionId, tags: []),
            policy: m.rule.policy,
            discovered: true
        )
    }
}

func slugify(_ text: String) -> String {
    text.trimmingCharacters(in: .whitespacesAndNewlines)
        .replacingOccurrences(of: #"[^A-Za-z0-9._-]+"#, with: "-", options: .regularExpression)
        .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
}
