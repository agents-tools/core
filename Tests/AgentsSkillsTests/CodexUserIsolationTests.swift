import AgentsCore
import AgentsInstructions
import AgentsManifest
import AgentsSkills
import AgentsUpdates
import Foundation
import StateTestSupport
import Testing

@Suite("Codex user skill isolation", .functionalFileSystem)
struct CodexUserIsolationTests {
  @Test(arguments: [false, true])
  func migratesVerifiedLegacyDeploymentDuringUpdateOrRestore(_ restore: Bool) throws {
    let fixture = try SkillFixture()
    try fixture.skill("demo", body: "locked")
    try fixture.commit()
    _ = try fixture.add(mode: .copy, scope: .user)
    let (privateSkill, sharedSkill) = try seedLegacy(fixture)
    let store = fixture.store(.user)
    #expect(try store.loadResolved().skills["demo"]?.installs["codex"] == .copy)
    #expect(try store.loadLedger().deployments.first?.target.root == "skills-codex")

    if restore {
      _ = try UpdateOperations.restore(
        scope: .user, environment: fixture.environment, offline: true)
    } else {
      _ = try SkillOperations.updateInstalled(
        scope: .user, environment: fixture.environment, apply: true)
    }

    #expect(try fixture.body(privateSkill).contains("locked"))
    #expect(!FileManager.default.fileExists(atPath: sharedSkill.path))
    #expect(try store.loadLedger().deployments.first?.target.root == "skills-codex-private")
  }

  @Test(arguments: [false, true])
  func rejectsOccupiedPrivateDestinationWithoutTransferringOwnership(_ dangling: Bool) throws {
    let fixture = try SkillFixture()
    try fixture.skill("demo", body: "owned")
    try fixture.commit()
    _ = try fixture.add(mode: .copy, scope: .user)
    let (privateSkill, sharedSkill) = try seedLegacy(fixture)
    if dangling {
      try FileManager.default.createSymbolicLink(
        atPath: privateSkill.path, withDestinationPath: "unrelated-missing-target")
    } else {
      try FileManager.default.createDirectory(at: privateSkill, withIntermediateDirectories: true)
      try Data("unmanaged".utf8).write(to: privateSkill.appendingPathComponent("SKILL.md"))
    }
    let store = fixture.store(.user)
    let before = try Data(contentsOf: store.resolvedURL)
    #expect(throws: (any Error).self) {
      try UpdateOperations.restore(scope: .user, environment: fixture.environment, offline: true)
    }
    #expect(try Data(contentsOf: store.resolvedURL) == before)
    #expect(try fixture.body(sharedSkill).contains("owned"))
    if dangling {
      #expect(
        try FileManager.default.destinationOfSymbolicLink(atPath: privateSkill.path)
          == "unrelated-missing-target")
    } else {
      #expect(try fixture.body(privateSkill) == "unmanaged")
    }
  }

  @Test(arguments: [false, true], [false, true])
  func instructionOnlyRestoreOrUpdatePreservesLegacySkillOwnership(
    _ restore: Bool, _ withLiveEdit: Bool
  ) throws {
    let fixture = try SkillFixture()
    try fixture.skill("demo", body: "managed")
    let instructions = fixture.repo.appendingPathComponent("instructions")
    try FileManager.default.createDirectory(at: instructions, withIntermediateDirectories: true)
    try Data("---\ndescription: Rules\n---\n\n# Rules\n\nRestored rules\n".utf8)
      .write(to: instructions.appendingPathComponent("rules.md"))
    try fixture.commit()
    _ = try fixture.add(mode: .copy, scope: .user)
    _ = try InstructionOperations.add(
      InstructionAddOptions(
        source: fixture.repo.path, names: ["rules"], agents: [.codex], scope: .user,
        environment: fixture.environment))
    let edit = try withLiveEdit ? installLiveRootSkill(fixture) : nil
    let instructionTarget = fixture.environment.homeDirectory.appendingPathComponent(
      ".codex/AGENTS.md")
    try FileManager.default.removeItem(at: instructionTarget)
    let (privateSkill, sharedSkill) = try seedLegacy(fixture)
    try FileManager.default.createDirectory(at: privateSkill, withIntermediateDirectories: true)
    try Data("unmanaged private".utf8).write(to: privateSkill.appendingPathComponent("SKILL.md"))

    if restore {
      _ = try InstructionOperations.installResolvedReport(
        scope: .user, environment: fixture.environment)
    } else {
      _ = try InstructionOperations.updateInstalled(
        scope: .user, environment: fixture.environment, apply: true)
    }
    let ledger = try fixture.store(.user).loadLedger()
    #expect(
      ledger.deployments.first { $0.route == "agents/skill@1" && $0.target.path == "demo" }?
        .target.root == "skills-codex")
    #expect(try String(contentsOf: instructionTarget, encoding: .utf8).contains("Restored rules"))
    #expect(try fixture.body(sharedSkill).contains("managed"))
    #expect(try fixture.body(privateSkill) == "unmanaged private")
    if let edit {
      let live = try #require(
        ledger.components.values.first { $0.kind == "skills" && $0.name == "live" })
      let resource = try #require(live.resources.first.flatMap { ledger.resources[$0] })
      #expect(resource.kind == .liveEdit && resource.path == ".")
      #expect(
        ledger.deployments.contains {
          $0.route == "agents/skill@1" && $0.target.root == "skills-codex-private"
            && $0.target.path == "live"
        })
      try edit.target.validate()
      #expect(
        try Data(contentsOf: edit.target.url.appendingPathComponent("SKILL.md")) == edit.bytes)
    } else {
      try SkillOperations.remove(
        skillNames: ["demo"], scope: .user, agents: [.codex], environment: fixture.environment)
      #expect(try fixture.body(privateSkill) == "unmanaged private")
      #expect(!FileManager.default.fileExists(atPath: sharedSkill.path))
    }
  }

  @Test func migrationKeepsCursorOwnedSharedLeafAndWarnsOnlyAboutUnmanagedLinks() throws {
    let fixture = try SkillFixture()
    try fixture.skill("demo", body: "shared")
    try fixture.commit()
    _ = try SkillOperations.add(
      AddOptions(
        source: fixture.repo.path, agents: [.codex, .cursor], scope: .user, mode: .copy, all: true,
        environment: fixture.environment))
    let (privateSkill, sharedSkill) = try seedLegacy(fixture)
    let sharedBefore = try fixture.body(sharedSkill)
    _ = try UpdateOperations.restore(scope: .user, environment: fixture.environment, offline: true)

    #expect(try fixture.body(sharedSkill) == sharedBefore)
    #expect(try fixture.body(privateSkill) == sharedBefore)
    let first = try SkillGovernance.inspect(
      scope: .user, agents: [.codex], environment: fixture.environment)
    #expect(first.checks.allSatisfy { $0.id != "codex-legacy-skill-link" })

    try SkillOperations.remove(
      skillNames: ["demo"], scope: .user, agents: [.cursor], environment: fixture.environment)
    try FileManager.default.createSymbolicLink(
      atPath: sharedSkill.path, withDestinationPath: privateSkill.path)
    let second = try SkillGovernance.inspect(
      scope: .user, agents: [.codex], environment: fixture.environment)
    #expect(second.checks.filter { $0.id == "codex-legacy-skill-link" }.count == 1)
    #expect(
      try SkillGovernance.inspect(
        scope: .user, agents: [.cursor], environment: fixture.environment
      ).checks.allSatisfy { $0.id != "codex-legacy-skill-link" })
  }

  @Test func installsUnderExplicitCodexHomeWhileAntigravityScansSharedHome() throws {
    let fixture = try SkillFixture()
    try fixture.skill("demo", body: "local")
    var environment = fixture.environment
    let override = fixture.root.appendingPathComponent("codex-override")
    environment.environment["CODEX_HOME"] = override.path
    _ = try SkillOperations.add(
      AddOptions(
        source: fixture.repo.path, agents: [.codex], scope: .user, mode: .edit, all: true,
        environment: environment))
    let privateSkill = override.appendingPathComponent("skills/demo")
    #expect(try fixture.body(privateSkill).contains("local"))
    #expect(
      try SkillOperations.listInstalled(
        scope: .user, agents: [.antigravity], environment: environment
      ).isEmpty)
    let sharedSkill = environment.homeDirectory.appendingPathComponent(".agents/skills/demo")
    try FileManager.default.createDirectory(
      at: sharedSkill.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(
      atPath: sharedSkill.path, withDestinationPath: privateSkill.path)
    #expect(
      try SkillOperations.listInstalled(
        scope: .user, agents: [.antigravity], environment: environment
      ).map(\.name) == ["demo"])
  }

  private func installLiveRootSkill(_ fixture: SkillFixture) throws
    -> (target: TargetPrecondition, bytes: Data)
  {
    let liveRoot = fixture.root.appendingPathComponent("live-root")
    try FileManager.default.createDirectory(at: liveRoot, withIntermediateDirectories: false)
    let liveFile = liveRoot.appendingPathComponent("SKILL.md")
    let original = Data("---\nname: live\ndescription: Live skill\n---\n\n# Live\n".utf8)
    try original.write(to: liveFile)
    _ = try SkillOperations.add(
      AddOptions(
        source: liveRoot.path, agents: [.codex], scope: .user, mode: .edit, all: true,
        environment: fixture.environment))
    let edited = original + Data("\nEdited at the source\n".utf8)
    try edited.write(to: liveFile)
    return (try TargetPrecondition(fixture.target("live", scope: .user)), edited)
  }

  private func seedLegacy(_ fixture: SkillFixture) throws -> (URL, URL) {
    let privateSkill = fixture.target("demo", scope: .user)
    let sharedSkill = fixture.environment.homeDirectory.appendingPathComponent(
      ".agents/skills/demo")
    try FileManager.default.createDirectory(
      at: sharedSkill.deletingLastPathComponent(), withIntermediateDirectories: true)
    if FileManager.default.fileExists(atPath: sharedSkill.path) {
      try FileManager.default.removeItem(at: privateSkill)
    } else {
      try FileManager.default.moveItem(at: privateSkill, to: sharedSkill)
    }
    let store = fixture.store(.user)
    var ledger = try store.loadLedger()
    let index = try #require(
      ledger.deployments.firstIndex {
        $0.route == "agents/skill@1" && $0.recipients == [.codex] && $0.target.path == "demo"
      })
    ledger.deployments[index].target.root = "skills-codex"
    try ResolvedLedgerCodec.encode(ledger, limits: .standard).write(to: store.resolvedURL)
    return (privateSkill, sharedSkill)
  }
}
