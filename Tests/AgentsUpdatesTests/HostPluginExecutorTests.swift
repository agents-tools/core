import AgentsCore
import AgentsManifest
import AgentsUpdates
import Foundation
import StateTestSupport
import Testing

@Suite("Host plugin execution")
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
