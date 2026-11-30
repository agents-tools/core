import AgentsCore
import Foundation
import NativeDocuments

struct ObservedHostPlugin {
  let id: String
  var name: String
  var installed: Bool?
  var explicit: Bool?
  var effective: Bool?
  var locations: [URL] = []
  var globalDisabled = false
  var projectRegistered = false
  var manifestDisabled = false
}

struct HostPluginInventory {
  var plugins: [String: ObservedHostPlugin] = [:]
  var marketplaces: Set<String> = []
  var exclusions: [String] = []
}

struct HostPluginLocations {
  let environment: RuntimeEnvironment
  var project: URL { environment.projectDirectory }
  var codexUser: URL {
    AgentRegistry.userSkillsDirectory(for: .codex, environment: environment)
      .deletingLastPathComponent()
  }
  var claudeUser: URL {
    AgentRegistry.userSkillsDirectory(for: .claudeCode, environment: environment)
      .deletingLastPathComponent()
  }
  var antigravityUser: URL { environment.homeDirectory.appendingPathComponent(".gemini/config") }
  var antigravityProject: URL { project.appendingPathComponent(".agents/plugins.json") }

  func codexConfig(_ scope: InstallScope) -> URL {
    (scope == .user ? codexUser : project.appendingPathComponent(".codex"))
      .appendingPathComponent("config.toml")
  }

  func claudeSettings(_ scope: ClaudePluginScope) -> URL {
    switch scope {
    case .user: claudeUser.appendingPathComponent("settings.json")
    case .project: project.appendingPathComponent(".claude/settings.json")
    case .local: project.appendingPathComponent(".claude/settings.local.json")
    }
  }

  func inventory(agent: AgentID, scope: InstallScope, claudeScope: ClaudePluginScope? = nil)
    throws -> HostPluginInventory
  {
    switch agent {
    case .codex: return try codex(scope)
    case .claudeCode:
      return try claude(claudeScope ?? (scope == .user ? .user : .project), scope: scope)
    case .antigravity: return try antigravity(scope)
    default: return .init()
    }
  }

  private func codex(_ scope: InstallScope) throws -> HostPluginInventory {
    let user = try HostPluginDocuments.read(codexConfig(.user), format: .toml)
    let local =
      scope == .project
      ? try HostPluginDocuments.read(codexConfig(.project), format: .toml) : nil
    let globalEntries = try HostPluginDocuments.fields(user?.hostValue(["plugins"]))
    let localEntries = try HostPluginDocuments.fields(local?.hostValue(["plugins"]))
    let marketplaceEntries = try HostPluginDocuments.fields(user?.hostValue(["marketplaces"]))
    var cache: [String: URL] = [:]
    let cacheRoot = codexUser.appendingPathComponent("plugins/cache")
    for marketplace in try HostPluginDocuments.directory(cacheRoot)
    where Self.isDirectory(marketplace) {
      for plugin in try HostPluginDocuments.directory(marketplace) where Self.isDirectory(plugin) {
        let versions = try HostPluginDocuments.directory(plugin).sorted {
          $0.lastPathComponent.compare($1.lastPathComponent, options: [.numeric, .literal])
            == .orderedDescending
        }
        if let bundle = try versions.first(where: { try Self.isDirectory($0) && isCodexBundle($0) })
        {
          cache[plugin.lastPathComponent + "@" + marketplace.lastPathComponent] = bundle
        }
      }
    }
    var catalogBundles: [String: URL] = [:]
    if scope == .project,
      let catalog = try HostMarketplace.read(
        at: project, manifest: ".agents/plugins/marketplace.json")
    {
      for id in localEntries.keys {
        if let bundle = try catalog.localBundle(for: id) { catalogBundles[id] = bundle }
      }
    }
    var result = HostPluginInventory(marketplaces: Set(marketplaceEntries.keys))
    for id in Set(cache.keys).union(globalEntries.keys).union(localEntries.keys).sorted() {
      let global = try HostPluginDocuments.fields(globalEntries[id])
      let project = try HostPluginDocuments.fields(localEntries[id])
      let globalToggle = try HostPluginDocuments.boolean(global["enabled"])
      let projectToggle = try HostPluginDocuments.boolean(project["enabled"])
      let bundle = catalogBundles[id] ?? cache[id]
      let configured = globalEntries[id] != nil || localEntries[id] != nil
      let installed: Bool? = bundle == nil ? (configured ? nil : false) : (configured ? true : nil)
      result.plugins[id] = .init(
        id: id, name: String(id.split(separator: "@").first ?? Substring(id)),
        installed: installed, explicit: scope == .user ? globalToggle : projectToggle,
        effective: installed == true ? (projectToggle ?? globalToggle ?? true) : nil,
        locations: bundle.map { [$0] } ?? [])
    }
    return result
  }

  private func isCodexBundle(_ url: URL) throws -> Bool {
    // Cache contents can be valid host bundles without a portable manifest.
    for manifest in [".codex-plugin/plugin.json", "plugin.json"] {
      if try HostPluginDocuments.read(url.appendingPathComponent(manifest)) != nil { return true }
    }
    return false
  }

  private func claude(_ selection: ClaudePluginScope, scope: InstallScope) throws
    -> HostPluginInventory
  {
    let registry = try HostPluginDocuments.read(
      claudeUser.appendingPathComponent("plugins/installed_plugins.json"))
    let entries = try HostPluginDocuments.fields(registry?.hostValue(["plugins"]))
    let scopes: [ClaudePluginScope] =
      scope == .user && selection == .user
      ? [.user] : [.user, .project, .local]
    var settings: [ClaudePluginScope: [String: NativeValue]] = [:]
    for level in scopes {
      let document = try HostPluginDocuments.read(
        claudeSettings(level), format: .jsonc(trailingCommas: true))
      settings[level] = try HostPluginDocuments.fields(document?.hostValue(["enabledPlugins"]))
    }
    let market = try HostPluginDocuments.read(
      claudeUser.appendingPathComponent("plugins/known_marketplaces.json"))
    var result = HostPluginInventory(
      marketplaces: Set(
        try HostPluginDocuments.fields(market?.hostValue([])).keys))
    let ids = settings.values.reduce(into: Set(entries.keys)) { $0.formUnion($1.keys) }
    for id in ids.sorted() {
      let installations = try HostPluginDocuments.list(entries[id]).map {
        try HostPluginDocuments.fields($0)
      }.compactMap { entry -> (ClaudePluginScope, URL?)? in
        guard let name = entry["scope"]?.hostString, let level = ClaudePluginScope(rawValue: name),
          scopes.contains(level)
        else { return nil }
        if level != .user, let root = entry["projectPath"]?.hostString,
          URL(fileURLWithPath: root).resolvingSymlinksInPath().path
            != project.resolvingSymlinksInPath().path
        {
          return nil
        }
        let path = entry["installPath"]?.hostString
        let url = path.flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : nil }
        return (level, url)
      }
      let selected = installations.filter { $0.0 == selection }
      let locations = scopes.reversed().flatMap { level in
        installations.filter { $0.0 == level }.compactMap(\.1).sorted { $0.path < $1.path }
      }.filter(Self.isDirectory)
      let explicit = try HostPluginDocuments.boolean(settings[selection]?[id])
      let effective = try scopes.reversed().lazy.compactMap {
        try HostPluginDocuments.boolean(settings[$0]?[id])
      }.first
      let installed =
        selected.isEmpty ? false : selected.contains { $0.1.map(Self.isDirectory) == true }
      result.plugins[id] = .init(
        id: id, name: String(id.split(separator: "@").first ?? Substring(id)),
        installed: installed, explicit: explicit,
        effective: locations.isEmpty ? nil : (effective ?? true), locations: locations)
    }
    return result
  }

  private func antigravity(_ scope: InstallScope) throws -> HostPluginInventory {
    let config = try HostPluginDocuments.read(antigravityUser.appendingPathComponent("config.json"))
    let settings = try HostPluginDocuments.fields(config?.hostValue(["plugins"]))
    let user = try antigravityBundles(at: antigravityUser.appendingPathComponent("plugins"))
    var project: [String: (name: String, url: URL, disabled: Bool)] = [:]
    var exclusions: [String] = []
    if scope == .project {
      let manifest = try HostPluginDocuments.read(antigravityProject)
      exclusions = try HostPluginDocuments.strings(manifest?.hostValue(["exclude"]))
      project = try antigravityBundles(at: self.project.appendingPathComponent(".agents/plugins"))
      var visited = Set<String>()
      for (id, bundle) in try antigravityEntries(
        in: antigravityProject, base: self.project, depth: 0, visited: &visited)
      where project[id] == nil {
        project[id] = bundle
      }
    }
    var result = HostPluginInventory(exclusions: exclusions)
    for id in Set(user.keys).union(project.keys).union(settings.keys).sorted() {
      let global = user[id]
      let local = project[id]
      let entry = try HostPluginDocuments.fields(settings[id])
      let toggle = try HostPluginDocuments.boolean(entry["enabled"])
      let excluded = exclusions.contains(id)
      let bundle = local ?? global
      let disabled = bundle?.disabled == true
      result.plugins[id] = .init(
        id: id, name: bundle?.name ?? id, installed: bundle != nil,
        explicit: scope == .user ? toggle : (excluded ? false : nil),
        effective: bundle == nil ? nil : !excluded && !disabled && toggle != false,
        locations: bundle.map { [$0.url] } ?? [],
        globalDisabled: global?.disabled == true || toggle == false,
        projectRegistered: local != nil,
        manifestDisabled: disabled)
    }
    return result
  }

  private static func isDirectory(_ url: URL) -> Bool {
    var directory: ObjCBool = false
    return FileManager.default.fileExists(atPath: url.path, isDirectory: &directory)
      && directory.boolValue
  }

  private typealias AntigravityBundle = (name: String, url: URL, disabled: Bool)

  private func antigravityBundles(at root: URL) throws -> [String: AntigravityBundle] {
    var result: [String: AntigravityBundle] = [:]
    for url in try HostPluginDocuments.directory(root) where Self.isDirectory(url) {
      result[url.lastPathComponent] = try antigravityBundle(at: url)
    }
    return result
  }

  private func antigravityBundle(at root: URL) throws -> AntigravityBundle? {
    guard let manifest = try Self.antigravityManifest(at: root) else { return nil }
    let name = try manifest.hostValue(["name"])?.hostString ?? root.lastPathComponent
    let disabled = try HostPluginDocuments.boolean(manifest.hostValue(["disabled"])) ?? false
    return (name, root, disabled)
  }

  static func antigravityManifest(at root: URL) throws -> NativeDocument? {
    for path in [".antigravity-plugin/plugin.json", "plugin.json"] {
      if let manifest = try HostPluginDocuments.read(root.appendingPathComponent(path)) {
        return manifest
      }
    }
    return nil
  }

  private func antigravityEntries(
    in file: URL, base: URL, depth: Int, visited: inout Set<String>
  ) throws -> [String: AntigravityBundle] {
    guard depth < 16 else {
      throw CoreError.invalidState("plugin discovery inheritance is too deep")
    }
    guard visited.insert(file.resolvingSymlinksInPath().path).inserted,
      let manifest = try HostPluginDocuments.read(file)
    else { return [:] }
    func resolved(_ text: String) -> URL {
      text.hasPrefix("/")
        ? URL(fileURLWithPath: text).standardizedFileURL
        : base.appendingPathComponent(text).standardizedFileURL
    }
    var result: [String: AntigravityBundle] = [:]
    for key in ["entries", "inherits"] {
      for entry in try HostPluginDocuments.list(manifest.hostValue([key])) {
        let fields = try HostPluginDocuments.fields(entry)
        guard let path = fields["path"]?.hostString, !path.isEmpty else { continue }
        let source = resolved(path)
        let include = try HostPluginDocuments.strings(fields["include_only"])
        let exclude = try HostPluginDocuments.strings(fields["exclude"])
        let candidates: [String: AntigravityBundle]
        if key == "inherits" {
          let parent = source.deletingLastPathComponent()
          let root =
            parent.lastPathComponent == ".agents" ? parent.deletingLastPathComponent() : parent
          candidates = try antigravityEntries(
            in: source, base: root, depth: depth + 1, visited: &visited)
        } else if let bundle = try antigravityBundle(at: source) {
          candidates = [source.lastPathComponent: bundle]
        } else {
          candidates = try antigravityBundles(at: source)
        }
        for (id, bundle) in candidates
        where result[id] == nil
          && (include.isEmpty || include.contains(id)) && !exclude.contains(id)
        {
          result[id] = bundle
        }
      }
    }
    return result
  }
}

struct HostMarketplace {
  let root: URL
  let name: String
  let paths: [String: URL]

  static func read(at root: URL, manifest: String) throws -> Self? {
    let file = try PathSafety.resolvedChild(base: root, subpath: manifest)
    guard let document = try HostPluginDocuments.read(file) else { return nil }
    guard let name = try document.hostValue(["name"])?.hostString,
      HostPluginDocuments.safeID(name), !name.contains("@")
    else { throw CoreError.invalidState("marketplace has no valid name") }
    let pluginRoot = try document.hostValue(["metadata", "pluginRoot"])?.hostString
    let base = try PathSafety.resolvedChild(base: root, subpath: pluginRoot ?? ".")
    var paths: [String: URL] = [:]
    for entry in try HostPluginDocuments.list(document.hostValue(["plugins"])) {
      let fields = try HostPluginDocuments.fields(entry)
      guard let plugin = fields["name"]?.hostString, HostPluginDocuments.safeID(plugin),
        !plugin.contains("@")
      else { continue }
      let path: String?
      switch fields["source"] {
      case .string(let relative):
        path = relative
      case .object(let source) where source["source"]?.hostString == "local":
        path = source["path"]?.hostString
      default:
        path = nil
      }
      guard let path, !path.isEmpty, !path.contains("://") else { continue }
      let directory = try PathSafety.resolvedChild(base: base, subpath: path)
      guard paths.updateValue(directory, forKey: plugin + "@" + name) == nil else {
        throw CoreError.invalidState("marketplace contains duplicate plugin IDs")
      }
    }
    return .init(root: root, name: name, paths: paths)
  }

  func localBundle(for id: String) throws -> URL? {
    guard let path = paths[id], let rootPath = PathSafety.realPath(root.path),
      let real = PathSafety.realPath(path.path),
      PathSafety.isContained(URL(fileURLWithPath: real), in: URL(fileURLWithPath: rootPath))
    else { return nil }
    return path
  }
}
