import Foundation

/// Settings edits use the native file's coordination and journal. Vendor commands run separately.
package enum HostPluginConfigurationRoute {
  case codex, antigravityProject

  private func route(_ scope: InstallScope) -> NativeTargetRoute {
    switch self {
    case .codex: return scope == .user ? .codexMCPUser : .codexMCPProject
    case .antigravityProject: return .antigravityPluginsProject
    }
  }

  private func requireScope(_ store: StateStore) throws {
    let route = route(store.scope)
    guard route.permits(store.scope) else {
      throw CoreError.unsupported("Plugin settings route requires project scope.")
    }
    guard store.scope == .project else { return }
    let file = try route.physicalDirectory(store.environment).appendingPathComponent(route.basename)
    try requireProjectAuthority(file, store: store)
  }

  private func requireProjectAuthority(_ file: URL, store: StateStore) throws {
    guard store.scope == .project else { return }
    let project = store.environment.projectDirectory.resolvingSymlinksInPath()
    guard PathSafety.isContained(file, in: project),
      try NativeTargetRoute.userRoute(at: file, environment: store.environment) == nil
    else {
      throw CoreError.unsupported(
        "The project plugin settings resolve outside project authority. Use user scope for user settings."
      )
    }
  }

  private func editableTarget(_ store: StateStore) throws -> MaterializationTarget {
    try requireScope(store)
    let target = try store.nativeTarget(for: route(store.scope))
    try requireProjectAuthority(target.url, store: store)
    if self == .codex, try store.hasMaterializationReceipt(for: target) {
      throw CoreError.unsupported(
        "Codex settings contain a private MCP materialization. Reconcile it before syncing host plugins."
      )
    }
    return target
  }

  package func validateScope(store: StateStore) throws {
    try requireScope(store)
  }

  package func checkEditable(store: StateStore) throws {
    try requireScope(store)
    try store.withReadLock(footprint: [route(store.scope)]) {
      _ = try editableTarget(store)
    }
  }

  package func edit(
    store: StateStore, maximumFileBytes: Int,
    checkpoint: @escaping (String) throws -> Void = { _ in },
    transform: (Data?) throws -> Data?
  ) throws {
    try requireScope(store)
    try store.withLock(footprint: [route(store.scope)]) {
      let target = try editableTarget(store)
      let before = try TargetPrecondition.readingFile(
        target.url, maximumFileBytes: maximumFileBytes)
      guard let after = try transform(before.bytes), after != before.bytes else { return }
      let transaction = FileTransaction(store: store, checkpoint: checkpoint)
      try transaction.replace(target.url, with: .data(after), expecting: before.evidence)
      try transaction.commit()
    }
  }
}
