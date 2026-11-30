import Foundation

/// Settings edits coordinate with the same physical writers as native component updates.
package enum HostPluginConfigurationRoute {
  case codex, antigravityProject

  package func edit(
    store: StateStore, maximumFileBytes: Int, transform: (Data?) throws -> Data?
  ) throws {
    let codexRoute: NativeTargetRoute = store.scope == .user ? .codexMCPUser : .codexMCPProject
    let routes: Set<NativeTargetRoute> = self == .codex ? [codexRoute] : []
    try store.withLock(footprint: routes) {
      let destination: URL
      switch self {
      case .codex:
        destination = try store.nativeTarget(for: codexRoute).url
      case .antigravityProject:
        guard store.scope == .project else { throw CoreError.unsafePath("expected project scope") }
        let root = NativeRootAuthority(
          loader: store.environment.projectDirectory, descendants: [".agents"])
        destination = try root.physicalDirectory().appendingPathComponent("plugins.json")
        try store.requireProjectNativeAuthority(at: destination)
      }
      try edit(destination, maximumFileBytes: maximumFileBytes, transform: transform)
    }
  }

  private func edit(
    _ destination: URL, maximumFileBytes: Int, transform: (Data?) throws -> Data?
  ) throws {
    let before = try TargetPrecondition.readingFile(destination, maximumFileBytes: maximumFileBytes)
    guard let after = try transform(before.bytes), after != before.bytes else { return }
    let parentURL = destination.deletingLastPathComponent()
    let parent = try DirectoryHandle(at: parentURL, create: true)
    let name = destination.lastPathComponent
    let staging = ".host-plugin-" + UUID().uuidString
    let temporary = try parent.makeDirectory(staging, syncParent: false)
    let temporaryIdentity = try temporary.objectIdentity
    var cleanStaging = true
    defer {
      if cleanStaging { try? parent.remove(staging, identity: temporaryIdentity) }
    }
    try temporary.write(
      name, data: after, preservingMetadataOf: before.evidence.exists ? name : nil,
      originalParent: parent, syncParent: false)
    try before.evidence.validate()
    guard try DirectoryHandle(at: parentURL).objectIdentity == parent.objectIdentity else {
      throw CoreError.invalidState("host configuration parent changed")
    }
    if !before.evidence.exists {
      try temporary.move(name, to: parent, named: name, mode: .exclusive)
      return
    }
    let candidate = try FileSnapshot.capture(
      name, from: temporary, maximumFileBytes: maximumFileBytes)
    try temporary.atomicRename(name, to: parent, named: name, mode: .exchange)
      .requireSuccess("replace host plugin configuration")
    cleanStaging = false
    // Restore the displaced object even if it is no longer a readable configuration file.
    if let displaced = try? FileSnapshot.capture(
      name, from: temporary, maximumFileBytes: maximumFileBytes),
      displaced.snapshot == before.evidence.snapshot
    {
      cleanStaging = true
      try parent.sync()
      return
    }
    if try parent.info(name).map({ FileObjectIdentity($0) }) == candidate.snapshot?.identity {
      try temporary.move(name, to: parent, named: name, mode: .exchange)
      cleanStaging = true
    }
    throw CoreError.invalidState("host configuration changed during publication")
  }
}
