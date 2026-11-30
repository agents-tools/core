import AgentsCore
import AgentsUpdates
import Foundation
import Testing

@Suite("Deterministic skill governance")
struct SkillGovernanceTests {
  @Test func comparesParsedNamesAndPhysicalFilesAgainstDefaultEnabledPlugins() throws {
    let fixture = try HostPluginFixture()
    let plugin = fixture.home.appendingPathComponent(".gemini/config/plugins/wrong-directory")
    try fixture.write(#"{"name":"pdf"}"#, at: plugin.appendingPathComponent("plugin.json"))
    let pluginSkill = plugin.appendingPathComponent("skills/different-leaf")
    try fixture.skill(path: pluginSkill, name: "review", description: "PDF")
    try fixture.skill(
      path: fixture.project.appendingPathComponent(".agents/skills/one"), name: "review",
      description: "Standalone")
    try fixture.skill(
      path: fixture.home.appendingPathComponent(".agents/skills/two"), name: "pdf:review",
      description: "Shared")
    let aliased = fixture.project.appendingPathComponent(".agents/skills/alias")
    try FileManager.default.createSymbolicLink(at: aliased, withDestinationURL: pluginSkill)
    let before = try FileHash.folderHash(fixture.root)
    let full = try SkillGovernance.inspect(
      agents: [.antigravity], environment: fixture.environment)
    #expect(full.checks.filter { $0.collision == .basenameOverlap }.count == 2)
    #expect(full.checks.filter { $0.collision == .divergentTarget }.count == 1)
    #expect(full.checks.allSatisfy { $0.agent == .antigravity && $0.status == .warning })
    #expect(full.skillBudgets?.first?.skills == 2)
    #expect(
      try SkillGovernance.inspect(agents: [.antigravity], environment: fixture.environment) == full)
    #expect(try FileHash.folderHash(fixture.root) == before)
    #expect(
      try SkillGovernance.inspect(agents: [.codex], environment: fixture.environment)
        .checks.allSatisfy { $0.collision == nil })
  }

  @Test func codexReadbackClassifiesRealpathAliasesAndDivergentCollisions() throws {
    let fixture = try HostPluginFixture()
    let plugin = fixture.home.appendingPathComponent(".codex/plugins/cache/curated/github/1")
    try fixture.codexBundle("curated/github/1")
    let pluginSkill = plugin.appendingPathComponent("skills/vendor-file")
    try fixture.skill(path: pluginSkill, name: "shared", description: "Plugin")
    let config = fixture.home.appendingPathComponent(".codex/config.toml")
    try fixture.write(#"[plugins."github@curated"]"# + "\n", at: config)
    let project = fixture.project.appendingPathComponent(".agents/skills")
    let user = fixture.home.appendingPathComponent(".codex/skills")
    try fixture.skill(
      path: project.appendingPathComponent("local-different"), name: "shared",
      description: "Project winner")
    try FileManager.default.createSymbolicLink(
      at: project.appendingPathComponent("local-same"),
      withDestinationURL: pluginSkill)
    try FileManager.default.createSymbolicLink(at: user, withDestinationURL: project)
    let report = try SkillGovernance.inspect(agents: [.codex], environment: fixture.environment)
    #expect(report.checks.compactMap(\.collision) == [.divergentTarget, .sameTarget])
    #expect(report.skillBudgets?.first?.utf8Bytes == ("shared" + "Project winner").utf8.count)
    #expect(report.skillBudgets?.first?.skills == 1)

    try fixture.write(#"[plugins."github@curated"]"# + "\nenabled = false\n", at: config)
    #expect(
      try SkillGovernance.inspect(agents: [.codex], environment: fixture.environment).checks.isEmpty
    )
  }

  @Test func claudeScopePrecedenceAndBudgetSkipInternalSkillsAndOpaqueSelfCollision() throws {
    let fixture = try HostPluginFixture(variables: ["SLASH_COMMAND_TOOL_CHAR_BUDGET": "12"])
    let claude = fixture.home.appendingPathComponent(".claude")
    let local = fixture.project.appendingPathComponent(".claude")
    let plugin = claude.appendingPathComponent("plugins/cache/work/vendor/1")
    try fixture.skill(
      path: plugin.appendingPathComponent("skills/vendor-name"), name: "vendor",
      description: "Vendé")
    try fixture.write(
      """
      {"plugins":{"vendor@work":[{"scope":"user","installPath":"\(plugin.path)"}]}}
      """, at: claude.appendingPathComponent("plugins/installed_plugins.json"))
    try fixture.write(
      #"{"enabledPlugins":{"vendor@work":false}}"#,
      at: claude.appendingPathComponent("settings.json"))
    try fixture.write(
      #"{"enabledPlugins":{"vendor@work":true}}"#,
      at: local.appendingPathComponent("settings.local.json"))
    let opaque = local.appendingPathComponent("skills/generated")
    try fixture.write(
      #"{"name":"generated"}"#, at: opaque.appendingPathComponent(".claude-plugin/plugin.json"))
    try fixture.skill(path: opaque, name: "both", description: "Root")
    try fixture.skill(
      path: opaque.appendingPathComponent("skills/another-name"), name: "both",
      description: "Child")
    try fixture.skill(
      path: local.appendingPathComponent("skills/internal"), name: "private",
      description: "Excluded", extra: "metadata: {internal: true}\n")

    let report = try SkillGovernance.inspect(
      agents: [.claudeCode], environment: fixture.environment)
    #expect(report.checks.compactMap(\.collision).isEmpty)
    #expect(report.checks.map(\.id) == ["skill-listing-budget"])
    let budget = try #require(report.skillBudgets?.first)
    #expect(budget.skills == 2)
    #expect(budget.advisoryThreshold == 12)
    #expect(budget.utf8Bytes == ("both" + "Root" + "vendor" + "Vendé").utf8.count)
    #expect(budget.estimate.contains("Estimated"))
  }

  @Test func unverifiedReadbackDoesNotInventAnEffectivePluginState() throws {
    let fixture = try HostPluginFixture()
    try fixture.declare(
      """
      components:
        - {kind: hostPlugin, name: github, pluginId: github@curated, agents: [codex]}
      """)
    try fixture.write(
      "[bad config", at: fixture.project.appendingPathComponent(".codex/config.toml"))
    let report = try SkillGovernance.inspect(agents: [.codex], environment: fixture.environment)
    #expect(report.hostPlugins.first?.drift == .unverified)
    #expect(report.hostPlugins.first?.effectiveEnabled == nil)
    #expect(report.hostPlugins.first?.installed == nil)
    #expect(report.checks.map(\.id) == ["host-plugin-unverified"])
    #expect(report.skillBudgets == nil)
  }

  @Test func emptyScopesOmitBudgetFromCodableGovernanceReport() throws {
    let fixture = try HostPluginFixture()
    let report = try SkillGovernance.inspect(environment: fixture.environment)
    #expect(report.checks.isEmpty)
    #expect(!report.recoveryPending)
    #expect(
      !String(decoding: try JSONEncoder().encode(report), as: UTF8.self).contains("skillBudgets"))
  }
}
