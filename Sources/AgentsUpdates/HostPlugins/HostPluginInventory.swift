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
  var projectBundle: URL?
  var manifestDisabled = false
}

struct HostPluginInventory {
  var plugins: [String: ObservedHostPlugin] = [:]
  /// A record with an unknown origin still reserves the host's marketplace name.
  var marketplaces: [String: [String?]] = [:]
  var declaredMarketplaces: [String: [String?]] = [:]
  var exclusions: [String] = []
  var inheritedExclusions: Set<String> = []
  var registersLocalPlugins = false
}

struct HostPluginLocations: Sendable {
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

  func inventory(
    agent: AgentID, scope: InstallScope, claudeScope: ClaudePluginScope? = nil,
    verifyMarketplace: Bool = false
  ) throws -> HostPluginInventory {
    switch agent {
    case .codex: return try codex(scope, verifyMarketplace: verifyMarketplace)
    case .claudeCode:
      return try claude(
        claudeScope ?? (scope == .user ? .user : .project), scope: scope,
        verifyMarketplace: verifyMarketplace)
    case .antigravity: return try antigravity(scope)
    default: return .init()
    }
  }

  private func codex(_ scope: InstallScope, verifyMarketplace: Bool) throws -> HostPluginInventory {
    let user = try HostPluginDocuments.read(codexConfig(.user), format: .toml)
    // The install command runs from the project even when its requested settings scope is user.
    let local =
      scope == .project || verifyMarketplace
      ? try HostPluginDocuments.read(codexConfig(.project), format: .toml) : nil
    let globalEntries = try HostPluginDocuments.fields(user?.hostValue(["plugins"]))
    let localEntries = try HostPluginDocuments.fields(
      scope == .project ? local?.hostValue(["plugins"]) : nil)
    var result = HostPluginInventory()
    for document in [user, local] {
      let registrations = try HostPluginDocuments.fields(document?.hostValue(["marketplaces"]))
      for (name, value) in registrations {
        let fields = try HostPluginDocuments.fields(value)
        let type = fields["source_type"]?.hostString
        let origin = fields["source"]?.hostString
        result.marketplaces[name, default: []].append(
          (type == "local" || type == "git") && fields["ref_name"] == nil ? origin : nil)
      }
    }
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
    let catalogPath = ".agents/plugins/marketplace.json"
    let personal = try HostMarketplace.read(at: environment.homeDirectory, manifest: catalogPath)
    let workspace =
      scope == .project || verifyMarketplace
      ? try HostMarketplace.read(at: project, manifest: catalogPath) : nil
    for catalog in [personal, workspace].compactMap({ $0 }) {
      result.marketplaces[catalog.name, default: []].append(catalog.root.path)
    }
    var catalogBundles: [String: URL] = [:]
    if scope == .project {
      for id in localEntries.keys {
        if let bundle = try workspace?.localBundle(for: id) { catalogBundles[id] = bundle }
      }
    }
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

  private static let claudeMarketplaceManifest = ".claude-plugin/marketplace.json"

  private func claude(
    _ selection: ClaudePluginScope, scope: InstallScope, verifyMarketplace: Bool
  ) throws -> HostPluginInventory {
    let registry = try HostPluginDocuments.read(
      claudeUser.appendingPathComponent("plugins/installed_plugins.json"))
    let entries = try HostPluginDocuments.fields(registry?.hostValue(["plugins"]))
    let levels: [ClaudePluginScope] = [.user, .project, .local]
    let scopes = scope == .user && selection == .user ? [.user] : levels
    var result = HostPluginInventory()
    var settings: [ClaudePluginScope: [String: NativeValue]] = [:]
    for level in verifyMarketplace ? levels : scopes {
      let document = try HostPluginDocuments.read(
        claudeSettings(level), format: .jsonc(trailingCommas: true))
      if scopes.contains(level) {
        settings[level] = try HostPluginDocuments.fields(document?.hostValue(["enabledPlugins"]))
      }
      if verifyMarketplace {
        let declared = try HostPluginDocuments.fields(
          document?.hostValue(["extraKnownMarketplaces"]))
        for (name, value) in declared {
          try result.declaredMarketplaces[name, default: []].append(claudeMarketplaceOrigin(value))
        }
      }
    }
    let market = try HostPluginDocuments.read(
      claudeUser.appendingPathComponent("plugins/known_marketplaces.json"))
    let registrations = try HostPluginDocuments.fields(market?.hostValue([]))
    for (name, value) in registrations {
      try result.marketplaces[name, default: []].append(claudeMarketplaceOrigin(value))
    }
    var catalogEntries: [String: [String: NativeValue]] = [:]
    func marketplaceDefault(for id: String) throws -> Bool? {
      let parts = id.split(separator: "@", omittingEmptySubsequences: false)
      guard parts.count == 2, HostPluginDocuments.safeID(String(parts[1])) else { return nil }
      let name = String(parts[1])
      if catalogEntries[name] == nil {
        catalogEntries[name] = try claudeCatalogEntries(
          name: name, registration: registrations[name])
      }
      return try HostPluginDocuments.boolean(catalogEntries[name]?[String(parts[0])])
    }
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
      let configured = try scopes.reversed().lazy.compactMap {
        try HostPluginDocuments.boolean(settings[$0]?[id])
      }.first
      let installed =
        selected.isEmpty ? false : selected.contains { $0.1.map(Self.isDirectory) == true }
      let manifest = try locations.first.flatMap {
        try HostPluginDocuments.read($0.appendingPathComponent(".claude-plugin/plugin.json"))
      }
      let name =
        try manifest?.hostValue(["name"])?.hostString
        ?? String(id.split(separator: "@").first ?? Substring(id))
      let effective: Bool? =
        try locations.isEmpty
        ? nil
        : configured ?? marketplaceDefault(for: id)
          ?? HostPluginDocuments.boolean(manifest?.hostValue(["defaultEnabled"])) ?? true
      result.plugins[id] = .init(
        id: id, name: name, installed: installed, explicit: explicit, effective: effective,
        locations: locations)
    }
    return result
  }

  private func claudeMarketplaceOrigin(_ record: NativeValue) throws -> String? {
    let fields = try HostPluginDocuments.fields(record)
    let source = try HostPluginDocuments.fields(fields["source"])
    switch source["source"]?.hostString {
    case "directory":
      return source["path"]?.hostString.flatMap { $0.hasPrefix("/") ? $0 : nil }
    case "file":
      guard let path = source["path"]?.hostString, path.hasPrefix("/") else { return nil }
      let file = URL(fileURLWithPath: path)
      guard file.lastPathComponent == "marketplace.json",
        file.deletingLastPathComponent().lastPathComponent == ".claude-plugin"
      else { return nil }
      return file.deletingLastPathComponent().deletingLastPathComponent().path
    case "git", "github":
      // The declaration's repository selector denotes the default catalog.
      if let path = source["path"] {
        guard let path = path.hostString, !path.contains("\\"),
          (try? PathSafety.sanitizeSubpath(path)) == Self.claudeMarketplaceManifest
        else { return nil }
      }
      let locator = source["source"]?.hostString == "github" ? "repo" : "url"
      return source["ref"] == nil ? source[locator]?.hostString : nil
    case "url":
      return source["ref"] == nil ? source["url"]?.hostString : nil
    default: return nil
    }
  }

  private func claudeCatalogEntries(name: String, registration: NativeValue?)
    throws -> [String: NativeValue]
  {
    let fields = try HostPluginDocuments.fields(registration)
    let source = try HostPluginDocuments.fields(fields["source"])
    let type = source["source"]?.hostString
    let file: URL
    if type == "file", let path = source["path"]?.hostString, path.hasPrefix("/") {
      file = URL(fileURLWithPath: path)
    } else {
      let installed = fields["installLocation"]?.hostString
      let location = installed ?? (type == "directory" ? source["path"]?.hostString : nil)
      if let location, !location.hasPrefix("/") { return [:] }
      let root =
        location.map { URL(fileURLWithPath: $0) }
        ?? claudeUser.appendingPathComponent("plugins/marketplaces").appendingPathComponent(name)
      if type == "url", !Self.isDirectory(root), installed != nil {
        file = root
      } else {
        let path =
          (type == "git" || type == "github") ? source["path"]?.hostString : nil
        file = try PathSafety.resolvedChild(
          base: root, subpath: path ?? Self.claudeMarketplaceManifest)
      }
    }
    guard let catalog = try HostPluginDocuments.read(file),
      try catalog.hostValue(["name"])?.hostString == name
    else { return [:] }
    var defaults: [String: NativeValue] = [:]
    for entry in try HostPluginDocuments.list(catalog.hostValue(["plugins"])) {
      let plugin = try HostPluginDocuments.fields(entry)
      if let id = plugin["name"]?.hostString, let value = plugin["defaultEnabled"] {
        defaults[id] = value
      }
    }
    return defaults
  }

  private func antigravity(_ scope: InstallScope) throws -> HostPluginInventory {
    let config = try HostPluginDocuments.read(antigravityUser.appendingPathComponent("config.json"))
    let settings = try HostPluginDocuments.fields(config?.hostValue(["plugins"]))
    var user = try antigravityBundles(at: antigravityUser.appendingPathComponent("plugins"))
    var personalTraversal = AntigravityDiscoveryTraversal(projectRoot: nil)
    let personal = try antigravityEntries(
      in: antigravityUser.appendingPathComponent("plugins.json"),
      base: antigravityUser, depth: 0, traversal: &personalTraversal)
    user.merge(personal.bundles) { first, _ in first }
    var project: [String: AntigravityBundle] = [:]
    var exclusions: [String] = []
    var inheritedExclusions = personal.exclusions
    var registersLocalPlugins = false
    if scope == .project, let realRoot = PathSafety.realPath(self.project.path) {
      let projectRoot = URL(fileURLWithPath: realRoot)
      var projectTraversal = AntigravityDiscoveryTraversal(projectRoot: projectRoot)
      project = try antigravityBundles(
        at: self.project.appendingPathComponent(".agents/plugins"), projectRoot: projectRoot)
      let discoveries = try antigravityEntries(
        in: antigravityProject, base: self.project, depth: 0, traversal: &projectTraversal)
      project.merge(discoveries.bundles) { first, _ in first }
      exclusions = discoveries.ownExclusions
      inheritedExclusions.formUnion(discoveries.inheritedExclusions)
      registersLocalPlugins = discoveries.registersLocalPlugins
    }
    var result = HostPluginInventory(
      exclusions: exclusions, inheritedExclusions: inheritedExclusions,
      registersLocalPlugins: registersLocalPlugins)
    for id in Set(user.keys).union(project.keys).union(settings.keys).sorted() {
      let global = user[id]
      let local = project[id]
      let entry = try HostPluginDocuments.fields(settings[id])
      let toggle = try HostPluginDocuments.boolean(entry["enabled"])
      let excluded = exclusions.contains(id) || inheritedExclusions.contains(id)
      let globalDisabled = global?.disabled == true || toggle == false
      let bundle = local ?? global
      let disabled = bundle?.disabled == true
      result.plugins[id] = .init(
        id: id, name: bundle?.name ?? id, installed: bundle != nil,
        explicit: scope == .user ? toggle : (excluded ? false : nil),
        effective: bundle == nil ? nil : !excluded && !disabled && !globalDisabled,
        locations: bundle.map { [$0.url] } ?? [],
        globalDisabled: globalDisabled,
        projectBundle: local?.url,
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

  private static func admittedAntigravityURL(_ url: URL, projectRoot: URL?) -> URL? {
    guard let projectRoot else { return url }
    guard !url.path.utf8.contains(0), let real = PathSafety.realPath(url.path) else { return nil }
    let physical = URL(fileURLWithPath: real)
    guard PathSafety.isContained(physical, in: projectRoot) else { return nil }
    let standard = url.standardizedFileURL
    // Keep an admitted alias for its directory ID, unless normalization changes its referent.
    return standard.path == url.path || PathSafety.realPath(standard.path) == real
      ? standard : physical
  }

  private func antigravityBundles(at root: URL, projectRoot: URL? = nil) throws
    -> [String: AntigravityBundle]
  {
    guard let root = Self.admittedAntigravityURL(root, projectRoot: projectRoot) else { return [:] }
    var result: [String: AntigravityBundle] = [:]
    for candidate in try HostPluginDocuments.directory(root) {
      guard let url = Self.admittedAntigravityURL(candidate, projectRoot: projectRoot),
        Self.isDirectory(url)
      else { continue }
      result[url.lastPathComponent] = try antigravityBundle(at: url, projectRoot: projectRoot)
    }
    return result
  }

  private func antigravityBundle(at root: URL, projectRoot: URL?) throws -> AntigravityBundle? {
    guard let manifest = try Self.antigravityManifest(at: root, projectRoot: projectRoot)
    else { return nil }
    let name = try manifest.hostValue(["name"])?.hostString ?? root.lastPathComponent
    let disabled = try HostPluginDocuments.boolean(manifest.hostValue(["disabled"])) ?? false
    return (name, root, disabled)
  }

  static func antigravityManifest(at root: URL, projectRoot: URL? = nil) throws -> NativeDocument? {
    for path in [".antigravity-plugin/plugin.json", "plugin.json"] {
      if let file = admittedAntigravityURL(
        root.appendingPathComponent(path), projectRoot: projectRoot),
        let manifest = try HostPluginDocuments.read(file)
      {
        return manifest
      }
    }
    return nil
  }

  private struct AntigravityDiscoveries {
    var bundles: [String: AntigravityBundle] = [:]
    var ownExclusions: [String] = []
    var inheritedExclusions: Set<String> = []
    var registersLocalPlugins = false
    var exclusions: Set<String> { inheritedExclusions.union(ownExclusions) }
  }

  private struct AntigravityDiscoveryTraversal {
    let projectRoot: URL?
    var active = Set<String>()
    var read: [[String]: AntigravityDiscoveries] = [:]
  }

  private func antigravityEntries(
    in file: URL, base: URL, depth: Int, traversal: inout AntigravityDiscoveryTraversal
  ) throws -> AntigravityDiscoveries {
    let projectRoot = traversal.projectRoot
    guard let file = Self.admittedAntigravityURL(file, projectRoot: projectRoot) else {
      return .init()
    }
    guard depth < 16 else {
      throw CoreError.invalidState("plugin discovery inheritance is too deep")
    }
    let filePath =
      (projectRoot == nil ? nil : PathSafety.realPath(file.path))
      ?? file.resolvingSymlinksInPath().path
    let key = [filePath, base.path]
    if let cached = traversal.read[key] { return cached }
    guard traversal.active.insert(filePath).inserted else { return .init() }
    defer { traversal.active.remove(filePath) }
    let readable = projectRoot == nil ? file : URL(fileURLWithPath: filePath)
    guard let manifest = try HostPluginDocuments.read(readable) else {
      traversal.read[key] = .init()
      return .init()
    }
    func resolved(_ text: String) -> URL {
      let path = text.hasPrefix("/") ? text : base.path + "/" + text
      let url = URL(fileURLWithPath: path)
      // Check project paths in kernel order, before lexical normalization can hide a symlink.
      return projectRoot == nil ? url.standardizedFileURL : url
    }
    var result = AntigravityDiscoveries(
      ownExclusions: try HostPluginDocuments.strings(manifest.hostValue(["exclude"])))
    for key in ["entries", "inherits"] {
      for entry in try HostPluginDocuments.list(manifest.hostValue([key])) {
        let fields = try HostPluginDocuments.fields(entry)
        guard let path = fields["path"]?.hostString, !path.isEmpty else { continue }
        let include = try HostPluginDocuments.strings(fields["include_only"])
        let exclude = try HostPluginDocuments.strings(fields["exclude"])
        if projectRoot != nil, key == "entries",
          path == HostPluginConfigurationRoute.antigravityLocalPluginsPath,
          include.isEmpty, exclude.isEmpty
        {
          result.registersLocalPlugins = true
        }
        guard let source = Self.admittedAntigravityURL(resolved(path), projectRoot: projectRoot)
        else { continue }
        let candidates: [String: AntigravityBundle]
        if key == "inherits" {
          let parent = source.deletingLastPathComponent()
          let root =
            parent.lastPathComponent == ".agents" ? parent.deletingLastPathComponent() : parent
          let inherited = try antigravityEntries(
            in: source, base: root, depth: depth + 1, traversal: &traversal)
          candidates = inherited.bundles
          result.inheritedExclusions.formUnion(inherited.exclusions)
        } else if let bundle = try antigravityBundle(at: source, projectRoot: projectRoot) {
          candidates = [source.lastPathComponent: bundle]
        } else {
          candidates = try antigravityBundles(at: source, projectRoot: projectRoot)
        }
        for (id, bundle) in candidates
        where result.bundles[id] == nil
          && (include.isEmpty || include.contains(id)) && !exclude.contains(id)
        {
          result.bundles[id] = bundle
        }
      }
    }
    traversal.read[key] = result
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
