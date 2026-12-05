import AgentsManifest
import Foundation
import StateTestSupport
import Synchronization
import Testing

@testable import AgentsCore
@testable import AgentsUpdates

@Suite("Host plugin execution", .functionalFileSystem)
struct HostPluginExecutorTests {
  @Test func dryRunAndOrdinaryUpdateDoNotInvokeOrWriteHostState() async throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      sources: {pack: {path: ./pack}}
      components:
        - {kind: hostPlugin, name: review, source: pack, path: review, agents: [codex, claude-code, antigravity]}
      """)
    try fixture.write(
      #"{"name":"work","plugins":[{"name":"review","source":{"source":"local","path":"./review"}}]}"#,
      at: fixture.project.appendingPathComponent("pack/.agents/plugins/marketplace.json"))
    try fixture.write(
      #"{"name":"work","plugins":[{"name":"review","source":"./review"}]}"#,
      at: fixture.project.appendingPathComponent("pack/.claude-plugin/marketplace.json"))
    let pack = fixture.project.appendingPathComponent("pack/review")
    try fixture.write(#"{"name":"review"}"#, at: pack.appendingPathComponent("plugin.json"))
    let runner = RecordingHostRunner { _, _ in .failed }
    let before = try FileHash.folderHash(fixture.root)
    let preview = try await HostPluginExecutor.sync(
      environment: fixture.environment, runner: runner)
    #expect(preview.allSatisfy { $0.outcome == nil })
    #expect(preview.map(\.status.agent) == [.codex, .claudeCode, .antigravity])
    #expect(
      preview[0].preview.commands == [
        [
          "codex", "plugin", "marketplace", "add",
          fixture.project.appendingPathComponent("pack").path,
        ],
        ["codex", "plugin", "add", "review@work", "--json"],
      ])
    #expect(
      preview[1].preview.commands.last == [
        "claude", "plugin", "enable", "review@work", "--scope", "project",
      ])
    #expect(preview[2].preview.commands.isEmpty)
    #expect(preview[2].preview.configurationChanges.first?.after == .appendPath("pack/review"))
    #expect(await runner.calls.isEmpty)
    #expect(
      try HostPluginExecutor.preview(
        agents: [.codex], environment: fixture.environment
      ).count == 1)
    #expect(try FileHash.folderHash(fixture.root) == before)

    _ = try UpdateOperations.preview(environment: fixture.environment)
    #expect(try FileHash.folderHash(fixture.root) == before)
    let ledger = try UpdateOperations.restore(environment: fixture.environment, offline: true)
    #expect(ledger.report.components.isEmpty)
    #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.home.path).isEmpty)
    #expect(
      !FileManager.default.fileExists(atPath: fixture.project.appendingPathComponent(".codex").path)
    )
  }

  @Test func codexInstallReadbackPreservesUnrelatedSettingsAndThenTogglesOffline() async throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      components:
        - {kind: hostPlugin, name: github, pluginId: github@curated, enabled: false, agents: [codex]}
      """, scope: .user)
    let config = fixture.home.appendingPathComponent(".codex/config.toml")
    let runner = RecordingHostRunner { argv, environment in
      #expect(environment.homeDirectory == fixture.home)
      guard argv == ["codex", "plugin", "add", "github@curated", "--json"] else { return .failed }
      do {
        try fixture.write(
          #"""
          # The host writes unrelated settings at the same time it installs a plugin.
          model = "new-model"
          [plugins."github@curated"]
          enabled = true
          [mcp_servers.unrelated]
          command = "keep"
          """# + "\n", at: config)
        try fixture.codexBundle("curated/github/1")
        return .success
      } catch { return .failed }
    }
    let installed = try await HostPluginExecutor.sync(
      scope: .user, apply: true, environment: fixture.environment, runner: runner)
    #expect(installed.first?.outcome == .installed)
    #expect(installed.first?.status.installed == true)
    #expect(installed.first?.status.explicitEnabled == false)
    #expect(installed.first?.status.effectiveEnabled == false)
    let output = try String(contentsOf: config, encoding: .utf8)
    #expect(output.contains("enabled = false"))
    #expect(output.contains("model = \"new-model\"") && output.contains("command = \"keep\""))
    #expect(output.contains("# The host writes unrelated settings"))

    try fixture.declare(
      """
      components:
        - {kind: hostPlugin, name: github, pluginId: github@curated, agents: [codex]}
      """, scope: .user)
    let changed = try await HostPluginExecutor.sync(
      scope: .user, apply: true, environment: fixture.environment, runner: runner)
    #expect(changed.first?.preview.status.drift == .enablement)
    #expect(changed.first?.outcome == .enabled)
    #expect(changed.first?.commandsRun == [])
    #expect(await runner.calls.count == 1)
    let repeated = try await HostPluginExecutor.sync(
      scope: .user, apply: true, environment: fixture.environment, runner: runner)
    #expect(repeated.first?.outcome == .unchanged)
  }

  @Test func timeoutIsReconciledAndCliFailuresAreIndependent() async throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      components:
        - {kind: hostPlugin, name: codex, pluginId: github@curated, agents: [codex]}
        - {kind: hostPlugin, name: claude, pluginId: review@work, agents: [claude-code], claudeScope: local}
        - {kind: hostPlugin, name: agy, pluginId: notes, agents: [antigravity]}
      """, scope: .user)
    let runner = RecordingHostRunner { argv, _ in
      switch argv.first {
      case "codex":
        do {
          try fixture.codexBundle("curated/github/1")
          try fixture.write(
            """
            [plugins."github@curated"]
            enabled = true
            """, at: fixture.home.appendingPathComponent(".codex/config.toml"))
          return .timeout
        } catch { return .failed }
      case "claude":
        #expect(argv == ["claude", "plugin", "install", "review@work", "--scope", "local"])
        return .authRequired
      case "agy": return .cliUnavailable
      default: return .failed
      }
    }
    let result = try await HostPluginExecutor.sync(
      scope: .user, apply: true, environment: fixture.environment, runner: runner)
    #expect(result.map(\.outcome) == [.timeout, .authRequired, .cliUnavailable])
    #expect(result[0].status.installed == true)
    #expect(result[0].status.effectiveEnabled == true)
    #expect(result[0].status.drift == .current)
    #expect(result[1].status.drift == .missing)
    #expect(result.allSatisfy { $0.commandsRun.count == 1 })
  }

  @Test func antigravityProjectRegistrationPreservesEntriesAndCannotOverrideGlobalDisable()
    async throws
  {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      components:
        - {kind: hostPlugin, name: project, source: ".", path: bundles/project, agents: [antigravity]}
        - {kind: hostPlugin, name: blocked, pluginId: blocked, agents: [antigravity]}
      """)
    try fixture.write(
      #"{"name":"namespace"}"#,
      at: fixture.project.appendingPathComponent("bundles/project/plugin.json"))
    try fixture.write(
      #"{"name":"different-name"}"#,
      at: fixture.home.appendingPathComponent(".gemini/config/plugins/blocked/plugin.json"))
    try fixture.write(
      #"{"plugins":{"blocked":{"enabled":false},"different-name":{"enabled":true}}}"#,
      at: fixture.home.appendingPathComponent(".gemini/config/config.json"))
    let discovery = fixture.project.appendingPathComponent(".agents/plugins.json")
    try fixture.write(#"{"entries":[{"path":"existing"}],"exclude":["some-other"]}"#, at: discovery)
    let runner = RecordingHostRunner { _, _ in .failed }
    let result = try await HostPluginExecutor.sync(
      apply: true, environment: fixture.environment, runner: runner)
    #expect(result.map(\.outcome) == [.installed, .unsupported])
    #expect(result[0].status.effectiveEnabled == true)
    #expect(result[1].status.effectiveEnabled == false)
    #expect(await runner.calls.isEmpty)
    let json = try #require(
      JSONSerialization.jsonObject(with: Data(contentsOf: discovery)) as? [String: Any])
    #expect(
      (json["entries"] as? [[String: String]])?.compactMap { $0["path"] }
        == ["existing", "bundles/project"])
    #expect(json["exclude"] as? [String] == ["some-other"])
  }

  @Test func antigravityUserUsesDirectoryIdentityAndValidatesBeforeInstall() async throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      sources: {pack: {path: ./pack}}
      components:
        - {kind: hostPlugin, name: local, source: pack, path: bundle, agents: [antigravity], enabled: false}
      """, scope: .user)
    let local = fixture.project.appendingPathComponent("pack/bundle")
    try fixture.write(#"{"name":"display-name"}"#, at: local.appendingPathComponent("plugin.json"))
    let runner = RecordingHostRunner { argv, _ in
      do {
        switch argv {
        case ["agy", "plugin", "validate", local.path]: return .success
        case ["agy", "plugin", "install", local.path]:
          try fixture.write(
            #"{"name":"display-name"}"#,
            at: fixture.home.appendingPathComponent(".gemini/config/plugins/bundle/plugin.json"))
          return .success
        case ["agy", "plugin", "disable", "bundle"]:
          try fixture.write(
            #"{"plugins":{"bundle":{"enabled":false}}}"#,
            at: fixture.home.appendingPathComponent(".gemini/config/config.json"))
          return .success
        default: return .failed
        }
      } catch { return .failed }
    }
    let result = try await HostPluginExecutor.sync(
      scope: .user, apply: true, environment: fixture.environment, runner: runner)
    #expect(result.first?.outcome == .installed)
    #expect(result.first?.status.explicitEnabled == false)
    #expect(result.first?.commandsRun.map { $0[2] } == ["validate", "install", "disable"])
  }

  @Test func processRunnerClosesInputClassifiesAuthenticationAndBoundsTimeout() async throws {
    let fixture = try HostPluginFixture()
    let command = fixture.root.appendingPathComponent("mock-host")
    try fixture.write(
      """
      #!/bin/sh
      test "$HOME" = "$1" || exit 2
      if read -r line; then exit 3; fi
      if test "$2" = auth; then
        echo 'Authentication required' >&2
        exit 1
      fi
      if test "$2" = sleep; then /bin/sleep 30; fi
      """, at: command)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: command.path)
    var environment = fixture.environment
    environment.environment["PATH"] = fixture.root.path
    let runner = ProcessHostPluginCommandRunner(timeout: .seconds(15))
    let shortTimeout = ProcessHostPluginCommandRunner(timeout: .seconds(1))
    #expect(
      await runner.run(argv: ["mock-host", fixture.home.path, "ok"], environment: environment)
        == .success)
    #expect(
      await runner.run(argv: ["mock-host", fixture.home.path, "auth"], environment: environment)
        == .authRequired)
    #expect(
      await shortTimeout.run(
        argv: ["mock-host", fixture.home.path, "sleep"], environment: environment) == .timeout)
    #expect(await runner.run(argv: ["absent-host"], environment: environment) == .cliUnavailable)
  }
}

actor RecordingHostRunner: HostPluginCommandRunner {
  private(set) var calls: [[String]] = []
  let action: @Sendable ([String], RuntimeEnvironment) -> HostPluginCommandResult

  init(_ action: @escaping @Sendable ([String], RuntimeEnvironment) -> HostPluginCommandResult) {
    self.action = action
  }

  func run(argv: [String], environment: RuntimeEnvironment) async -> HostPluginCommandResult {
    calls.append(argv)
    return action(argv, environment)
  }
}

final class HostPluginFixture: Sendable {
  let root: URL
  let environment: RuntimeEnvironment
  var home: URL { environment.homeDirectory }
  var project: URL { environment.projectDirectory }

  init(variables: [String: String] = [:]) throws {
    root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "host-plugin-tests-" + UUID().uuidString)
    environment = RuntimeEnvironment(
      projectDirectory: root.appendingPathComponent("project"),
      homeDirectory: root.appendingPathComponent("home"), environment: variables)
    for directory in [environment.homeDirectory, environment.projectDirectory] {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
  }

  deinit { try? FileManager.default.removeItem(at: root) }

  func write(_ text: String, at url: URL) throws {
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
  }

  func declare(_ text: String, scope: InstallScope = .project) throws {
    let store = StateStore(scope: scope, environment: environment)
    try write("version: 1\n" + text, at: store.declarationURL)
  }

  func codexBundle(_ path: String) throws {
    try write(
      #"{"name":"github"}"#,
      at: home.appendingPathComponent(".codex/plugins/cache/" + path + "/.codex-plugin/plugin.json")
    )
  }

  func skill(
    path: URL, name: String, description: String, extra: String = ""
  ) throws {
    try write(
      "---\nname: '\(name)'\ndescription: '\(description)'\n\(extra)---\n\nBody\n",
      at: path.appendingPathComponent("SKILL.md"))
  }
}

extension HostPluginExecutorTests {
  @Test func projectCodexSymlinkCannotToggleUserSettings() async throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      components:
        - {kind: hostPlugin, name: github, pluginId: github@curated, enabled: false, agents: [codex]}
      """)
    let userConfig = fixture.home.appendingPathComponent(".codex/config.toml")
    try fixture.write(#"[plugins."github@curated"]"# + "\nenabled = true\n", at: userConfig)
    try fixture.codexBundle("curated/github/1")
    try FileManager.default.createSymbolicLink(
      at: fixture.project.appendingPathComponent(".codex"),
      withDestinationURL: userConfig.deletingLastPathComponent())
    let before = try Data(contentsOf: userConfig)
    let preview = try HostPluginExecutor.preview(environment: fixture.environment)
    #expect(preview.first?.status.drift == .unsupported)
    #expect(preview.first?.configurationChanges.isEmpty == true)
    let runner = RecordingHostRunner { _, _ in .failed }
    let result = try await HostPluginExecutor.sync(
      apply: true, environment: fixture.environment, runner: runner)
    #expect(result.first?.outcome == .unsupported)
    #expect(result.first?.diagnostic?.contains("project authority") == true)
    #expect(await runner.calls.isEmpty)
    #expect(try Data(contentsOf: userConfig) == before)
  }

  @Test(arguments: [AgentID.codex, .claudeCode])
  func rejectsForeignMarketplaceAndUsesVerifiedBundleOrigin(_ agent: AgentID) async throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      sources: {pack: {path: ./pack}}
      components:
        - {kind: hostPlugin, name: review, source: pack, path: review, agents: [\(agent.rawValue)]}
      """)
    let pack = fixture.project.appendingPathComponent("pack")
    let foreign = fixture.project.appendingPathComponent("unrelated")
    try FileManager.default.createDirectory(at: foreign, withIntermediateDirectories: true)
    try fixture.write(
      #"{"name":"work","plugins":[{"name":"review","source":"./review"}]}"#,
      at: pack.appendingPathComponent(
        agent == .codex ? ".agents/plugins/marketplace.json" : ".claude-plugin/marketplace.json"))
    try fixture.write(
      #"{"name":"review"}"#, at: pack.appendingPathComponent("review/plugin.json"))
    let registration = fixture.home.appendingPathComponent(
      agent == .codex ? ".codex/config.toml" : ".claude/plugins/known_marketplaces.json")
    func registrationText(_ path: URL) -> String {
      agent == .codex
        ? "[marketplaces.work]\nsource_type = 'local'\nsource = '\(path.path)'\n"
        : #"{"work":{"source":{"source":"directory","path":"\#(path.path)"}}}"#
    }
    let foreignRegistration = registrationText(foreign)
    try fixture.write(foreignRegistration, at: registration)
    let runner = RecordingHostRunner { _, _ in .failed }
    let result = try await HostPluginExecutor.sync(
      apply: true, environment: fixture.environment, runner: runner)
    #expect(result.first?.outcome == .unsupported)
    #expect(result.first?.diagnostic?.contains("provenance") == true)
    #expect(await runner.calls.isEmpty)

    let alias = fixture.project.appendingPathComponent("same-producer")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: pack)
    try fixture.write(registrationText(alias), at: registration)
    let preview = try HostPluginExecutor.preview(environment: fixture.environment)
    let host = agent == .codex ? "codex" : "claude"
    #expect(preview.first?.status.drift == .missing)
    #expect(
      preview.first?.commands.first?.prefix(3) == [
        host, "plugin", agent == .codex ? "add" : "install",
      ])

    try FileManager.default.removeItem(at: registration)
    let add = [host, "plugin", "marketplace", "add", pack.path]
    let registrationRunner = RecordingHostRunner { argv, _ in
      guard argv == add else { return .failed }
      do {
        try fixture.write(foreignRegistration, at: registration)
        return .success
      } catch { return .failed }
    }
    let readback = try await HostPluginExecutor.sync(
      apply: true, environment: fixture.environment, runner: registrationRunner)
    #expect(readback.first?.outcome == .unsupported)
    #expect(await registrationRunner.calls == [add])
  }

  @Test(arguments: ["github", "git"])
  func claudeRejectsCustomCatalogPathForADefaultRepositorySelector(_ type: String) async throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      components:
        - {kind: hostPlugin, name: review, pluginId: review@work, marketplace: https://github.com/team/work.git, agents: [claude-code]}
      """, scope: .user)
    let registry = fixture.home.appendingPathComponent(".claude/plugins/known_marketplaces.json")
    let repository =
      type == "github" ? #""repo":"team/work""# : #""url":"https://github.com/team/work.git""#
    func record(_ path: String) -> String {
      """
      {"work":{"source":{"source":"\(type)",\(repository),"path":"\(path)"}}}
      """
    }
    try fixture.write(record("catalogs/foreign.json"), at: registry)
    let runner = RecordingHostRunner { _, _ in .failed }
    let rejected = try await HostPluginExecutor.sync(
      scope: .user, apply: true, environment: fixture.environment, runner: runner)
    #expect(rejected.first?.outcome == .unsupported)
    #expect(rejected.first?.diagnostic?.contains("provenance") == true)
    #expect(await runner.calls.isEmpty)

    try fixture.write(record("./.claude-plugin/marketplace.json"), at: registry)
    let preview = try HostPluginExecutor.preview(scope: .user, environment: fixture.environment)
    #expect(
      preview.first?.commands.first == [
        "claude", "plugin", "install", "review@work", "--scope", "user",
      ])
  }

  @Test func claudeDetectsForeignMarketplaceDeclaredInProjectSettings() async throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      components:
        - {kind: hostPlugin, name: review, pluginId: review@work, marketplace: https://github.com/team/work.git, agents: [claude-code]}
      """, scope: .user)
    try fixture.write(
      #"{"work":{"source":{"source":"github","repo":"team/work"}}}"#,
      at: fixture.home.appendingPathComponent(".claude/plugins/known_marketplaces.json"))
    try fixture.write(
      #"{"extraKnownMarketplaces":{"work":{"source":{"source":"github","repo":"other/work"}}}}"#,
      at: fixture.project.appendingPathComponent(".claude/settings.json"))
    let runner = RecordingHostRunner { _, _ in .failed }
    let result = try await HostPluginExecutor.sync(
      scope: .user, apply: true, environment: fixture.environment, runner: runner)
    #expect(result.first?.outcome == .unsupported)
    #expect(result.first?.diagnostic?.contains("provenance") == true)
    #expect(await runner.calls.isEmpty)
  }

  @Test(arguments: [false, true])
  func codexDetectsForeignDiscoveredMarketplaceDuringUserSync(_ personal: Bool) async throws {
    let fixture = try HostPluginFixture()
    let bundle = fixture.project.appendingPathComponent("pack/review")
    let catalog = #"{"name":"work","plugins":[{"name":"review","source":"./review"}]}"#
    try fixture.write(
      catalog, at: fixture.project.appendingPathComponent("pack/.agents/plugins/marketplace.json"))
    try fixture.write(#"{"name":"review"}"#, at: bundle.appendingPathComponent("plugin.json"))
    let root = personal ? fixture.home : fixture.project
    try fixture.write(catalog, at: root.appendingPathComponent(".agents/plugins/marketplace.json"))
    try fixture.declare(
      """
      sources: {pack: {path: "\(bundle.deletingLastPathComponent().path)"}}
      components:
        - {kind: hostPlugin, name: review, source: pack, path: review, agents: [codex]}
      """, scope: .user)

    let runner = RecordingHostRunner { _, _ in .failed }
    let result = try await HostPluginExecutor.sync(
      scope: .user, apply: true, environment: fixture.environment, runner: runner)
    #expect(result.first?.outcome == .unsupported)
    #expect(result.first?.diagnostic?.contains("provenance") == true)
    #expect(await runner.calls.isEmpty)
  }

  @Test func antigravityProjectBundleRequiresTheDeclaredPhysicalPath() async throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      components:
        - {kind: hostPlugin, name: review, source: ".", path: wanted/review, agents: [antigravity]}
      """)
    let wanted = fixture.project.appendingPathComponent("wanted/review")
    let wrong = fixture.project.appendingPathComponent("wrong/review")
    for bundle in [wanted, wrong] {
      try fixture.write(#"{"name":"review"}"#, at: bundle.appendingPathComponent("plugin.json"))
    }
    let registry = fixture.project.appendingPathComponent(".agents/plugins.json")
    let foreign = #"{"entries":[{"path":"wrong/review"}]}"#
    try fixture.write(foreign, at: registry)
    let runner = RecordingHostRunner { _, _ in .failed }
    let blocked = try await HostPluginExecutor.sync(
      apply: true, environment: fixture.environment, runner: runner)
    #expect(blocked.first?.outcome == .unsupported)
    #expect(try String(contentsOf: registry, encoding: .utf8) == foreign)

    let alias = fixture.project.appendingPathComponent("alias")
    try FileManager.default.createDirectory(at: alias, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(
      at: alias.appendingPathComponent("review"), withDestinationURL: wanted)
    try fixture.write(#"{"entries":[{"path":"alias/review"}]}"#, at: registry)
    let verified = try await HostPluginExecutor.sync(
      apply: true, environment: fixture.environment, runner: runner)
    #expect(verified.first?.outcome == .unchanged)
    #expect(await runner.calls.isEmpty)
  }

  @Test func codexReadsLargeUserConfigBeyondFiftyKilobytes() throws {
    let fixture = try HostPluginFixture()
    var config = ""
    for index in 0..<900 {
      config +=
        "[projects.\"/tmp/project-\(String(format: "%04d", index))/with/a/long/workspace/path\"]\n"
        + "trust_level = \"trusted\"\n\n"
    }
    config += "[plugins.\"github@curated\"]\nenabled = true\n"
    #expect(config.utf8.count > 60_000)
    try fixture.write(config, at: fixture.home.appendingPathComponent(".codex/config.toml"))
    try fixture.write(
      #"{"name":"github"}"#,
      at: fixture.home.appendingPathComponent(
        ".codex/plugins/cache/curated/github/1.0.0/.codex-plugin/plugin.json"))
    let plugins = try HostPluginExecutor.inspect(
      scope: .user, agents: [.codex], environment: fixture.environment)
    #expect(plugins.count == 1)
    #expect(plugins.first?.pluginId == "github@curated")
    #expect(plugins.first?.installed == true)
    #expect(plugins.first?.effectiveEnabled == true)
    #expect(plugins.first?.drift == .current)
  }

  @Test func resolvesActiveLocalExportedHostPlugins() throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      sources: {pack: {path: ./pack}}
      uses:
        - {group: active, source: pack}
        - {group: inactive, source: pack, condition: {scopes: [user]}}
      """)
    try fixture.write(
      """
      version: 1
      exports: [active, inactive]
      groups:
        active:
          components:
            - {kind: hostPlugin, name: local-review, source: ".", path: review, agents: [antigravity]}
        inactive:
          components:
            - {kind: hostPlugin, name: inactive-review, pluginId: inactive, agents: [antigravity]}
      """,
      at: fixture.project.appendingPathComponent("pack/.agent/agents.yaml"))
    try fixture.write(
      #"{"name":"review"}"#, at: fixture.project.appendingPathComponent("pack/review/plugin.json"))
    let preview = try HostPluginExecutor.preview(
      agents: [.antigravity], environment: fixture.environment)
    #expect(preview.map(\.status.name) == ["local-review"])
    #expect(preview.first?.configurationChanges.first?.after == .appendPath("pack/review"))
    #expect(
      try HostPluginExecutor.preview(
        agents: [.codex], environment: fixture.environment
      ).isEmpty)
  }

  @Test func unavailableActiveExportIsReportedWithoutRunningCommands() async throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      sources: {remote: {url: https://example.invalid/pack.git}}
      uses: [{source: remote, group: exported, condition: {agents: [codex]}}]
      """)
    let runner = RecordingHostRunner { _, _ in .failed }
    let result = try await HostPluginExecutor.sync(
      apply: true, environment: fixture.environment, runner: runner)
    #expect(result.map(\.status.name) == ["remote:exported"])
    #expect(result.first?.status.pluginId == nil)
    #expect(result.first?.status.desiredEnabled == nil)
    #expect(result.first?.outcome == .unsupported)
    #expect(await runner.calls.isEmpty)
  }

  @Test func conflictingDeclarationsAreRejectedBeforeHostMutation() async throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      components:
        - {kind: hostPlugin, name: first, pluginId: review@work, agents: [claude-code]}
        - {kind: hostPlugin, name: second, pluginId: review@work, agents: [claude-code], enabled: false, claudeScope: project}
      """)
    let before = try FileHash.folderHash(fixture.root)
    let runner = RecordingHostRunner { _, _ in .failed }
    let result = try await HostPluginExecutor.sync(
      apply: true, environment: fixture.environment, runner: runner)
    #expect(result.map(\.outcome) == [.unsupported, .unsupported])
    #expect(result.allSatisfy { $0.diagnostic?.contains("conflicting enabled states") == true })
    #expect(await runner.calls.isEmpty)
    #expect(try FileHash.folderHash(fixture.root) == before)
  }

  @Test func antigravityDisabledSourceDoesNotWriteProjectRegistry() async throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      components:
        - {kind: hostPlugin, name: review, source: ".", path: bundles/review, agents: [antigravity]}
      """)
    try fixture.write(
      #"{"name":"review","disabled":true}"#,
      at: fixture.project.appendingPathComponent("bundles/review/plugin.json"))
    let runner = RecordingHostRunner { _, _ in .failed }
    let preview = try HostPluginExecutor.preview(environment: fixture.environment)
    #expect(preview.first?.status.drift == .unsupported)
    #expect(preview.first?.configurationChanges.isEmpty == true)
    let result = try await HostPluginExecutor.sync(
      apply: true, environment: fixture.environment, runner: runner)
    #expect(result.first?.outcome == .unsupported)
    #expect(await runner.calls.isEmpty)
    #expect(
      !FileManager.default.fileExists(
        atPath: fixture.project.appendingPathComponent(".agents/plugins.json").path))
  }

  @Test func antigravityProjectShadowOfDisabledGlobalPluginAgreesWithDoctor() async throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      components:
        - {kind: hostPlugin, name: review, source: ".", path: .agents/plugins/review, agents: [antigravity]}
      """)
    let local = fixture.project.appendingPathComponent(".agents/plugins/review")
    try fixture.write(#"{"name":"local"}"#, at: local.appendingPathComponent("plugin.json"))
    try fixture.skill(
      path: local.appendingPathComponent("skills/check"), name: "check", description: "Local")
    try fixture.write(
      #"{"name":"global","disabled":true}"#,
      at: fixture.home.appendingPathComponent(".gemini/config/plugins/review/plugin.json"))
    let runner = RecordingHostRunner { _, _ in .failed }
    let result = try await HostPluginExecutor.sync(
      apply: true, environment: fixture.environment, runner: runner)
    let report = try SkillGovernance.inspect(
      agents: [.antigravity], environment: fixture.environment)
    #expect(result.first?.outcome == .unsupported)
    #expect(result.first?.status == report.hostPlugins.first)
    #expect(result.first?.status.effectiveEnabled == false)
    #expect(report.skillBudgets == nil)
    #expect(await runner.calls.isEmpty)
  }

  @Test func cancellationRetainsCompletedResultsAndReconcilesTheInFlightCommand() async throws {
    try await runHighPriorityHostTest {
      try await Self.checkCancellationRetainsCompletedResults()
    }
  }

  private static func checkCancellationRetainsCompletedResults() async throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      components:
        - {kind: hostPlugin, name: first, pluginId: existing@work, agents: [claude-code]}
        - {kind: hostPlugin, name: running, pluginId: second@work, agents: [codex]}
        - {kind: hostPlugin, name: unstarted, pluginId: third@work, agents: [codex]}
      """, scope: .user)
    let first = fixture.home.appendingPathComponent(".claude/plugins/cache/existing")
    try fixture.write(
      #"{"name":"existing"}"#, at: first.appendingPathComponent(".claude-plugin/plugin.json"))
    try fixture.write(
      #"{"plugins":{"existing@work":[{"scope":"user","installPath":"\#(first.path)"}]}}"#,
      at: fixture.home.appendingPathComponent(".claude/plugins/installed_plugins.json"))
    let runner = CancellationHostRunner(fixture: fixture)
    let task = Task(priority: .high) {
      try await HostPluginExecutor.sync(
        scope: .user, apply: true, environment: fixture.environment, runner: runner)
    }
    await runner.waitForCommand()
    task.cancel()
    await runner.finishCommand()
    let result = try await task.value
    #expect(result.map(\.status.name) == ["first", "running"])
    #expect(result.map(\.outcome) == [.unchanged, .failed])
    #expect(result.last?.status.installed == true)
    #expect(result.last?.diagnostic?.contains("cancelled") == true)
    #expect(await runner.calls == [["codex", "plugin", "add", "second@work", "--json"]])
  }

  @Test(arguments: [false, true])
  func codexSyncHoldsCommandLocksThroughReadbackAndCancelsWaiters(_ cancelHolder: Bool) async throws
  {
    try await runHighPriorityHostTest {
      try await Self.checkCodexSyncHoldsCommandLocks(cancelHolder)
    }
  }

  private static func checkCodexSyncHoldsCommandLocks(_ cancelHolder: Bool) async throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      components:
        - {kind: hostPlugin, name: github, pluginId: github@curated, agents: [codex]}
      """, scope: .user)
    try fixture.declare(
      """
      components:
        - {kind: hostPlugin, name: second, pluginId: second@work, agents: [codex]}
      """)
    let runner = RecordingHostRunner { argv, _ in
      guard argv.count == 5 else { return .failed }
      do {
        if argv[3] == "github@curated" {
          try fixture.codexBundle("curated/github/1")
          try fixture.write(
            #"[plugins."github@curated"]"# + "\nenabled = true\n",
            at: fixture.home.appendingPathComponent(".codex/config.toml"))
        } else {
          try fixture.codexBundle("work/second/1")
          try fixture.write(
            #"[plugins."second@work"]"# + "\nenabled = true\n",
            at: fixture.project.appendingPathComponent(".codex/config.toml"))
        }
        return .success
      } catch {
        Issue.record(error)
        return .failed
      }
    }
    let gate = HostReadbackGate()
    let holder = Task(priority: .high) {
      try await HostPluginExecutor.$beforeCommandReadbackForTesting.withValue({ await gate.pause() }
      ) {
        try await HostPluginExecutor.sync(
          scope: .user, apply: true, environment: fixture.environment, runner: runner)
      }
    }
    defer {
      holder.cancel()
      Task(priority: .high) { await gate.resume() }
    }
    try await waitForHostSync { await gate.isPaused }
    if cancelHolder { holder.cancel() }

    let contended = Mutex(false)
    let cancelled = Mutex(false)
    let interrupted = Task(priority: .high) {
      defer { cancelled.withLock { $0 = true } }
      return try await CodexHostCommandLock.$contentionObserverForTesting.withValue({
        contended.withLock { $0 = true }
      }) {
        try await HostPluginExecutor.sync(
          apply: true, environment: fixture.environment, runner: runner)
      }
    }
    defer { interrupted.cancel() }
    try await waitForHostSync { contended.withLock { $0 } }
    interrupted.cancel()
    try await waitForHostSync(timeout: .seconds(2)) { cancelled.withLock { $0 } }
    let cancelledResult = try await interrupted.value
    #expect(cancelledResult.first?.outcome == .failed)
    #expect(cancelledResult.first?.diagnostic?.contains("cancelled") == true)
    #expect(cancelledResult.first?.commandsRun.isEmpty == true)

    let nextContended = Mutex(false)
    let next = Task(priority: .high) {
      try await CodexHostCommandLock.$contentionObserverForTesting.withValue({
        nextContended.withLock { $0 = true }
      }) {
        try await HostPluginExecutor.sync(
          apply: true, environment: fixture.environment, runner: runner)
      }
    }
    defer { next.cancel() }
    try await waitForHostSync { nextContended.withLock { $0 } }
    #expect(await runner.calls == [["codex", "plugin", "add", "github@curated", "--json"]])
    await gate.resume()

    let first = try await holder.value
    #expect(first.first?.outcome == (cancelHolder ? .failed : .installed))
    #expect(first.first?.status.effectiveEnabled == true)
    let second = try await next.value
    #expect(second.first?.outcome == .installed)
    #expect(await runner.calls.last == ["codex", "plugin", "add", "second@work", "--json"])
  }
}

private func runHighPriorityHostTest(
  _ body: @escaping @Sendable () async throws -> Void
) async throws {
  let task = Task(priority: .high) { try await body() }
  try await withTaskCancellationHandler {
    try await task.value
  } onCancel: {
    task.cancel()
  }
}

private func waitForHostSync(
  timeout: Duration = .seconds(10), until ready: @escaping @Sendable () async -> Bool
) async throws {
  let waiter = Task(priority: .high) {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
      if await ready() { return true }
      try await Task.sleep(for: .milliseconds(10))
    }
    return await ready()
  }
  let satisfied = try await withTaskCancellationHandler {
    try await waiter.value
  } onCancel: {
    waiter.cancel()
  }
  try #require(satisfied)
}

private actor HostReadbackGate {
  private var release: CheckedContinuation<Void, Never>?
  private var resumed = false
  var isPaused: Bool { release != nil }

  func pause() async {
    guard !resumed else { return }
    await withCheckedContinuation { release = $0 }
  }

  func resume() {
    resumed = true
    release?.resume()
    release = nil
  }
}

private actor CancellationHostRunner: HostPluginCommandRunner {
  let fixture: HostPluginFixture
  private(set) var calls: [[String]] = []
  private var started: CheckedContinuation<Void, Never>?
  private var release: CheckedContinuation<Void, Never>?

  init(fixture: HostPluginFixture) { self.fixture = fixture }

  func waitForCommand() async {
    guard calls.isEmpty else { return }
    await withCheckedContinuation { started = $0 }
  }

  func finishCommand() {
    release?.resume()
    release = nil
  }

  func run(argv: [String], environment: RuntimeEnvironment) async -> HostPluginCommandResult {
    calls.append(argv)
    if calls.count == 1 {
      await withCheckedContinuation {
        release = $0
        started?.resume()
        started = nil
      }
    }
    do {
      try fixture.codexBundle("work/second/1")
      try fixture.write(
        #"[plugins."second@work"]"# + "\nenabled = true\n",
        at: fixture.home.appendingPathComponent(".codex/config.toml"))
      return .success
    } catch { return .failed }
  }
}
