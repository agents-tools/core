import AgentsCore
import AgentsManifest
import Foundation

struct HostPluginTarget {
  let declaration: HostPluginDeclaration
  let agent: AgentID
  let scope: InstallScope
  let id: String?
  let bundle: URL?
  let marketplaceName: String?
  let marketplaceSource: String?
  let issue: (HostPluginDrift, String)?

  var claudeScope: ClaudePluginScope? {
    guard agent == .claudeCode else { return nil }
    return declaration.claudeScope ?? (scope == .user ? .user : .project)
  }

  static let supportedAgents: Set<AgentID> = [.codex, .claudeCode, .antigravity]

  static func load(
    scope: InstallScope, agents: [AgentID]?, environment: RuntimeEnvironment
  ) throws -> [Self] {
    let store = StateStore(scope: scope, environment: environment)
    let declaration = try store.loadDeclaration()
    let recipients = Set(agents ?? AgentID.allCases)
    let root = scope == .user ? store.directory : environment.projectDirectory
    let groups = Dictionary(uniqueKeysWithValues: declaration.groups.map { ($0.name, $0) })
    #if os(macOS)
      let platform = DeclarationPlatform.macOS
    #else
      let platform = DeclarationPlatform.linux
    #endif
    var targets: [Self] = []
    var seenGroups = Set<String>()
    func permits(_ condition: DeclarationCondition?, agent: AgentID) -> Bool {
      (condition?.agents?.contains(agent) ?? true)
        && (condition?.scopes?.contains(scope) ?? true)
        && (condition?.platforms?.contains(platform) ?? true)
    }
    func add(_ components: [ComponentDeclaration], agents selected: Set<AgentID>) {
      for component in components {
        guard case .hostPlugin(let plugin) = component else { continue }
        for agent in plugin.agents where selected.contains(agent) {
          targets.append(
            resolve(
              plugin, agent: agent, scope: scope, root: root, sources: declaration.sources,
              environment: environment))
        }
      }
    }
    func visit(_ use: GroupUseDeclaration, agents selected: Set<AgentID>) {
      guard use.source == nil || use.source == ".", let group = groups[use.name] else { return }
      let allowed = selected.filter { agent in
        permits(use.condition, agent: agent) && permits(group.condition, agent: agent)
          && seenGroups.insert(group.name + "\0" + agent.rawValue).inserted
      }
      guard !allowed.isEmpty else { return }
      add(group.components, agents: allowed)
      for nested in group.uses { visit(nested, agents: allowed) }
    }
    add(declaration.components, agents: recipients)
    for use in declaration.uses { visit(use, agents: recipients) }
    return targets
  }

  private static func resolve(
    _ declaration: HostPluginDeclaration, agent: AgentID, scope: InstallScope, root: URL,
    sources: [String: SourceDeclaration], environment: RuntimeEnvironment
  ) -> Self {
    func target(
      id: String? = nil, bundle: URL? = nil, marketplaceName: String? = nil,
      marketplaceSource: String? = nil, issue: (HostPluginDrift, String)? = nil
    ) -> Self {
      .init(
        declaration: declaration, agent: agent, scope: scope, id: id, bundle: bundle,
        marketplaceName: marketplaceName, marketplaceSource: marketplaceSource, issue: issue)
    }
    guard supportedAgents.contains(agent) else {
      return target(issue: (.unsupported, "This agent has no host plugin sync adapter."))
    }
    do {
      switch declaration.selector {
      case .marketplace(let id, let marketplace):
        let market = id.split(separator: "@", omittingEmptySubsequences: false)
        let catalog = market.count == 2 ? String(market[1]) : nil
        let source = marketplace.map { value in
          if value.hasPrefix("~/") {
            return environment.homeDirectory.appendingPathComponent(String(value.dropFirst(2))).path
          }
          let local = root.appendingPathComponent(value).standardizedFileURL
          if value.hasPrefix(".")
            || (!value.hasPrefix("/") && FileManager.default.fileExists(atPath: local.path))
          {
            return local.path
          }
          return value
        }
        if agent == .antigravity {
          guard source == nil else {
            return target(
              id: id, issue: (.unsupported, "Antigravity uses its host marketplace catalog."))
          }
          return target(id: String(market[0]))
        }
        guard market.count == 2, market.allSatisfy({ HostPluginDocuments.safeID(String($0)) })
        else {
          return target(id: id, issue: (.unsupported, "The host requires a plugin@marketplace ID."))
        }
        return target(id: id, marketplaceName: catalog, marketplaceSource: source)
      case .bundle(let alias, let path):
        let source = sources[alias]
        if alias != ".", source?.kind != .local || source?.requirement != nil {
          return target(
            issue: (.unverified, "Host plugin source has no locally readable checkout."))
        }
        let sourceRoot = source?.localURL(environment: environment) ?? root
        let discovery = try PathSafety.resolvedChild(base: sourceRoot, subpath: source?.path ?? ".")
        let bundle = try PathSafety.resolvedChild(base: discovery, subpath: path)
        guard let real = PathSafety.realPath(bundle.path),
          let admitted = PathSafety.realPath(sourceRoot.path),
          PathSafety.isContained(URL(fileURLWithPath: real), in: URL(fileURLWithPath: admitted))
        else {
          return target(issue: (.unverified, "The contained plugin bundle could not be read."))
        }
        if agent == .antigravity {
          guard try HostPluginLocations.antigravityManifest(at: bundle) != nil else {
            return target(issue: (.unsupported, "The bundle has no Antigravity plugin manifest."))
          }
          let id = bundle.lastPathComponent
          guard HostPluginDocuments.safeID(id) else {
            return target(
              issue: (.unsupported, "The Antigravity plugin directory has an invalid name."))
          }
          return target(id: id, bundle: bundle)
        }
        let manifest =
          agent == .codex
          ? ".agents/plugins/marketplace.json" : ".claude-plugin/marketplace.json"
        for directory in discovery.path == sourceRoot.path ? [sourceRoot] : [discovery, sourceRoot]
        {
          guard let catalog = try HostMarketplace.read(at: directory, manifest: manifest) else {
            continue
          }
          let matches = try catalog.paths.keys.sorted().filter { id in
            guard let location = try catalog.localBundle(for: id) else { return false }
            return PathSafety.realPath(location.path) == real
          }
          if matches.count == 1 {
            return target(
              id: matches[0], bundle: bundle, marketplaceName: catalog.name,
              marketplaceSource: catalog.root.path)
          }
          if matches.count > 1 {
            return target(
              issue: (.unsupported, "Multiple marketplace IDs refer to this plugin bundle."))
          }
        }
        return target(
          issue: (.unsupported, "No host marketplace entry identifies this plugin bundle."))
      }
    } catch {
      return target(issue: (.unverified, "Host plugin source metadata could not be read."))
    }
  }
}
