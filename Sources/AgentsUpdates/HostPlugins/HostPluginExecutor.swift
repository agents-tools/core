import AgentsCore
import Foundation
import NativeDocuments

/// Read-only host inventory and explicit, independently reconciled plugin synchronization.
public enum HostPluginExecutor {
  public static func inspect(
    scope: InstallScope = .project, agents: [AgentID]? = nil,
    environment: RuntimeEnvironment = .init(), includeUnmanaged: Bool = true
  ) throws -> [HostPluginStatus] {
    let targets = try HostPluginTarget.load(scope: scope, agents: agents, environment: environment)
    let locations = HostPluginLocations(environment: environment)
    var result = targets.map { plan($0, locations: locations).preview.status }
    if includeUnmanaged {
      for agent in AgentID.allCases
      where HostPluginTarget.supportedAgents.contains(agent) && (agents?.contains(agent) ?? true) {
        let known = Set(targets.filter { $0.agent == agent }.compactMap(\.id))
        do {
          let inventory = try locations.inventory(agent: agent, scope: scope)
          result += inventory.plugins.values.filter { !known.contains($0.id) }.map {
            .init(
              agent: agent, scope: scope, claudeScope: nil, name: $0.name, pluginId: $0.id,
              desiredEnabled: nil, installed: $0.installed, explicitEnabled: $0.explicit,
              effectiveEnabled: $0.effective, locations: $0.locations,
              drift: $0.installed == nil ? .unverified : .current, diagnostic: nil)
          }
        } catch  where targets.contains(where: { $0.agent == agent }) {
          // The declared entries already report the same unreadable host inventory.
        } catch {
          result.append(
            .init(
              agent: agent, scope: scope, claudeScope: nil, name: agent.displayName, pluginId: nil,
              desiredEnabled: nil, installed: nil, explicitEnabled: nil, effectiveEnabled: nil,
              locations: [], drift: .unverified,
              diagnostic: "Host plugin inventory could not be read."))
        }
      }
    }
    return result.sorted {
      ($0.agent.rawValue, $0.name, $0.pluginId ?? "", $0.claudeScope?.rawValue ?? "")
        < ($1.agent.rawValue, $1.name, $1.pluginId ?? "", $1.claudeScope?.rawValue ?? "")
    }
  }

  public static func preview(
    scope: InstallScope = .project, agents: [AgentID]? = nil,
    environment: RuntimeEnvironment = .init()
  ) throws -> [HostPluginPreview] {
    let locations = HostPluginLocations(environment: environment)
    return try HostPluginTarget.load(scope: scope, agents: agents, environment: environment)
      .map { plan($0, locations: locations).preview }
  }

  public static func sync(
    scope: InstallScope = .project, agents: [AgentID]? = nil, apply: Bool = false,
    environment: RuntimeEnvironment = .init(),
    runner: any HostPluginCommandRunner = ProcessHostPluginCommandRunner()
  ) async throws -> [HostPluginSyncResult] {
    let targets = try HostPluginTarget.load(scope: scope, agents: agents, environment: environment)
    let locations = HostPluginLocations(environment: environment)
    if !apply {
      return targets.map {
        let preview = plan($0, locations: locations).preview
        return .init(
          preview: preview, status: preview.status, outcome: nil, commandsRun: [], diagnostic: nil)
      }
    }

    var result: [HostPluginSyncResult] = []
    for target in targets {
      try Task.checkCancellation()
      result.append(await applyTarget(target, locations: locations, runner: runner))
    }
    return result
  }

  private enum CommandRole {
    case marketplace, validate, install, toggle
  }

  private struct Command {
    let role: CommandRole
    let argv: [String]
  }

  private struct Plan {
    let preview: HostPluginPreview
    let commands: [Command]
    let edits: [HostPluginConfigurationChange]
  }

  private static func plan(
    _ target: HostPluginTarget, locations: HostPluginLocations
  ) -> Plan {
    let enabled = target.declaration.enabled
    var observed: ObservedHostPlugin?
    func report(
      _ drift: HostPluginDrift, _ reason: String? = nil, commands: [Command] = [],
      changes: [HostPluginConfigurationChange] = [], edits: [HostPluginConfigurationChange] = []
    ) -> Plan {
      let status = HostPluginStatus(
        agent: target.agent, scope: target.scope, claudeScope: target.claudeScope,
        name: target.declaration.name, pluginId: target.id, desiredEnabled: enabled,
        installed: observed?.installed, explicitEnabled: observed?.explicit,
        effectiveEnabled: observed?.effective, locations: observed?.locations ?? [],
        drift: drift, diagnostic: reason)
      return .init(
        preview: .init(
          status: status, commands: commands.map(\.argv), configurationChanges: changes),
        commands: commands, edits: edits)
    }
    if let issue = target.issue { return report(issue.0, issue.1) }
    guard let id = target.id else { return report(.unverified, "Host plugin ID is unavailable.") }

    do {
      let inventory = try locations.inventory(
        agent: target.agent, scope: target.scope, claudeScope: target.claudeScope)
      observed = inventory.plugins[id] ?? .init(id: id, name: id, installed: false)
      if target.agent == .antigravity, target.scope == .project, target.bundle != nil,
        observed?.projectRegistered != true
      {
        observed?.installed = false
      }

      if target.agent == .antigravity, enabled {
        if target.scope == .project, observed?.globalDisabled == true {
          return report(
            .unsupported, "Project scope cannot re-enable a globally disabled Antigravity plugin.")
        }
        if observed?.manifestDisabled == true {
          return report(.unsupported, "The Antigravity plugin manifest disables the plugin.")
        }
      }

      let missing = observed?.installed != true
      let toggle =
        observed?.effective != enabled || observed?.explicit.map { $0 != enabled } == true
      if !missing && !toggle { return report(.current) }
      var commands: [Command] = []
      var changes: [HostPluginConfigurationChange] = []
      var edits: [HostPluginConfigurationChange] = []
      func command(_ role: CommandRole, _ argv: [String]) {
        commands.append(.init(role: role, argv: argv))
      }
      func change(
        _ file: URL, key: [String], before: HostPluginConfigurationValue?,
        after: HostPluginConfigurationValue,
        direct: Bool = false
      ) {
        let value = HostPluginConfigurationChange(
          file: file, key: key, before: before, after: after)
        changes.append(value)
        if direct { edits.append(value) }
      }

      switch target.agent {
      case .codex:
        if missing {
          if let source = target.marketplaceSource, let catalog = target.marketplaceName,
            !inventory.marketplaces.contains(catalog)
          {
            command(.marketplace, ["codex", "plugin", "marketplace", "add", source])
          }
          command(.install, ["codex", "plugin", "add", id, "--json"])
        }
        if toggle {
          change(
            locations.codexConfig(target.scope), key: ["plugins", id, "enabled"],
            before: observed?.explicit.map(HostPluginConfigurationValue.boolean),
            after: .boolean(enabled),
            direct: true)
        }
      case .claudeCode:
        let scope = target.claudeScope!
        let args = ["--scope", scope.rawValue]
        if missing {
          if let source = target.marketplaceSource, let catalog = target.marketplaceName,
            !inventory.marketplaces.contains(catalog)
          {
            command(.marketplace, ["claude", "plugin", "marketplace", "add", source])
          }
          command(.install, ["claude", "plugin", "install", id] + args)
        }
        if toggle {
          command(.toggle, ["claude", "plugin", enabled ? "enable" : "disable", id] + args)
          change(
            locations.claudeSettings(scope), key: ["enabledPlugins", id],
            before: observed?.explicit.map(HostPluginConfigurationValue.boolean),
            after: .boolean(enabled))
        }
      case .antigravity where target.scope == .user:
        if missing {
          let selector: String
          if let bundle = target.bundle {
            command(.validate, ["agy", "plugin", "validate", bundle.path])
            selector = bundle.path
          } else if case .marketplace(let raw, _) = target.declaration.selector {
            selector = raw
          } else {
            return report(
              .unsupported, "Antigravity requires a readable plugin directory or marketplace ID.")
          }
          command(.install, ["agy", "plugin", "install", selector])
        }
        if toggle {
          command(.toggle, ["agy", "plugin", enabled ? "enable" : "disable", id])
          change(
            locations.antigravityUser.appendingPathComponent("config.json"),
            key: ["plugins", id, "enabled"],
            before: observed?.explicit.map(HostPluginConfigurationValue.boolean),
            after: .boolean(enabled))
        }
      case .antigravity:
        if missing {
          guard let bundle = target.bundle else {
            return report(
              .unsupported,
              "A project Antigravity plugin needs a local bundle or an existing installation.")
          }
          let root = locations.project.path
          let path =
            PathSafety.isContained(bundle, in: locations.project)
            ? PathSafety.relativePath(bundle.path, to: root) : bundle.path
          change(
            locations.antigravityProject, key: ["entries"], before: nil, after: .appendPath(path),
            direct: true)
        }
        let prior = inventory.exclusions
        var next = prior.filter { $0 != id }
        if !enabled { next.append(id) }
        if next != prior {
          change(
            locations.antigravityProject, key: ["exclude"], before: .strings(prior),
            after: .strings(next), direct: true)
        }
      default:
        return report(.unsupported, "This agent has no host plugin sync adapter.")
      }
      let drift: HostPluginDrift =
        missing
        ? (observed?.installed == nil ? .unverified : .missing) : .enablement
      return report(drift, commands: commands, changes: changes, edits: edits)
    } catch {
      return report(.unverified, "Host plugin inventory could not be read.")
    }
  }

  private static func applyTarget(
    _ target: HostPluginTarget, locations: HostPluginLocations, runner: any HostPluginCommandRunner
  ) async -> HostPluginSyncResult {
    let initial = plan(target, locations: locations)
    var current = initial
    var ran: [[String]] = []
    var edited = false
    var installed = false
    func finish(_ outcome: HostPluginOutcome, _ diagnostic: String? = nil) -> HostPluginSyncResult {
      .init(
        preview: initial.preview, status: current.preview.status, outcome: outcome,
        commandsRun: ran, diagnostic: diagnostic ?? current.preview.status.diagnostic)
    }

    while !Task.isCancelled {
      let status = current.preview.status
      if status.drift == .unsupported { return finish(.unsupported) }
      if let command = current.commands.first(where: {
        $0.role != .validate || !ran.contains($0.argv)
      }) {
        guard !ran.contains(command.argv) else {
          return finish(.failed, "Host readback did not confirm the completed command.")
        }
        ran.append(command.argv)
        let result = await runner.run(argv: command.argv, environment: locations.environment)
        current = plan(target, locations: locations)
        switch result {
        case .success:
          if command.role == .install, current.preview.status.installed == true { installed = true }
          continue
        case .cliUnavailable: return finish(.cliUnavailable)
        case .authRequired: return finish(.authRequired)
        case .timeout: return finish(.timeout)
        case .failed: return finish(.failed)
        }
      }

      if !current.edits.isEmpty {
        guard !edited else {
          return finish(.failed, "Host readback did not confirm the settings edit.")
        }
        edited = true
        do {
          try edit(target: target, changes: current.edits, environment: locations.environment)
          current = plan(target, locations: locations)
          if initial.preview.status.installed != true, current.preview.status.installed == true {
            installed = true
          }
          continue
        } catch {
          current = plan(target, locations: locations)
          return finish(.failed, "Host plugin settings could not be edited.")
        }
      }
      guard status.drift == .current else {
        return finish(.failed, "Host readback could not verify the declared plugin state.")
      }
      if installed { return finish(.installed) }
      if edited || !ran.isEmpty { return finish(target.declaration.enabled ? .enabled : .disabled) }
      return finish(.unchanged)
    }
    return finish(.failed, "Host plugin synchronization was cancelled.")
  }

  private static func edit(
    target: HostPluginTarget, changes: [HostPluginConfigurationChange],
    environment: RuntimeEnvironment
  ) throws {
    let store = StateStore(scope: target.scope, environment: environment)
    let codex = target.agent == .codex
    let route: HostPluginConfigurationRoute = codex ? .codex : .antigravityProject
    try route.edit(store: store, maximumFileBytes: HostPluginDocuments.maximumBytes) { bytes in
      let document = try HostPluginDocuments.parse(
        bytes ?? Data((codex ? "" : "{}\n").utf8), format: codex ? .toml : .json)
      var edits: [NativeRegionEdit] = []
      for change in changes {
        let region = NativeRegion(keys: change.key)
        let existing = try document.read(region)
        let expected = existing.map(NativeExpectedRegion.owned) ?? .absent
        switch change.after {
        case .boolean(let desired):
          _ = try HostPluginDocuments.boolean(existing?.value)
          edits.append(.put(region: region, expected: expected, value: .boolean(desired)))
        case .appendPath(let path):
          let entries = try HostPluginDocuments.list(existing?.value)
          guard
            try !entries.contains(where: {
              try HostPluginDocuments.fields($0)["path"]?.hostString == path
            })
          else { continue }
          let entry = NativeValue.object(["path": .string(path)])
          if existing == nil {
            edits.append(.put(region: region, expected: .absent, value: .array([entry])))
          } else {
            edits.append(.append(region: region, expected: expected, value: entry))
          }
        case .strings:
          let id = target.id!
          let before = try HostPluginDocuments.strings(existing?.value)
          var after = before.filter { $0 != id }
          if !target.declaration.enabled { after.append(id) }
          if before != after {
            edits.append(
              .put(
                region: region, expected: expected, value: .array(after.map(NativeValue.string))))
          }
        }
      }
      return try edits.isEmpty ? nil : document.prepare(edits).bytes
    }
  }
}
