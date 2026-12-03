import AgentsCore
import CPlatform
import Foundation
import Testing

@Suite("Watch mirror exclusion", .functionalFileSystem)
struct WatchMirrorConcurrencyTests {
  @Test(.functionalFileSystem, arguments: [false, true])
  func parentDeathKeepsGitDeletionExclusive(_ packed: Bool) throws {
    let fixture = try WatchGitFixture()
    let first = try fixture.head()
    try fixture.watch.add("source", environment: fixture.environment)
    try fixture.rewrite("replacement")
    _ = try fixture.watch.status(environment: fixture.environment)
    if packed { try fixture.mirrorGit(["pack-refs", "--all"]) }
    let pause = try GitTransactionPause(
      root: fixture.root, hooks: fixture.mirror.appendingPathComponent("hooks"),
      condition:
        "[ \"$ref\" = \"refs/agents-watch/\(first)\" ] && [ \"$new\" = \"\(String(repeating: "0", count: first.count))\" ]"
    )
    defer { pause.terminate() }
    let parent = try stateTestProcess(
      root: fixture.root, arguments: ["watch-seen", ""], functionalSync: true)
    defer { terminateProcess(parent) }
    try pause.wait()
    let locks = try gitLocks(fixture)
    try #require(!locks.isEmpty)
    let committed = try fixture.stateBytes()

    // Kill only Swift. Git and its prepared hook remain alive with the real deletion locks.
    terminateProcess(parent)
    try #require(kill(pause.git, 0) == 0)
    try #require(kill(pause.hook, 0) == 0)
    let contention = try ProcessSignal(at: fixture.root.appendingPathComponent("writer-contended"))
    let acknowledger = try stateTestProcess(
      root: fixture.root, arguments: ["watch-acknowledge", first], functionalSync: true)
    defer { terminateProcess(acknowledger) }
    #expect(try contention.receive() == "contended")
    #expect(acknowledger.isRunning)
    #expect(!exists(fixture.root.appendingPathComponent("writer-finished")))
    #expect(try fixture.stateBytes() == committed)
    let currentLocks = try gitLocks(fixture)
    #expect(currentLocks == locks)

    // Recovery and re-acknowledgment must follow the surviving Git child's completion.
    try finishProcesses([acknowledger], root: fixture.root, resuming: pause)
    #expect(try fixture.store.loadWatch().sources[fixture.id]?.seen == .revision(first))
    #expect(try fixture.watchRefs() == [first])
    #expect(try gitLocks(fixture).isEmpty)
    try fixture.mirrorGit(["reflog", "expire", "--expire=now", "--all"])
    try fixture.mirrorGit(["gc", "--prune=now"])
    #expect(try fixture.cachedInstruction(first).contains("initial"))
  }

  @Test(.functionalFileSystem)
  func temporaryListingAndFirstSubscriptionCompleteWithoutSharedMirror() throws {
    let fixture = try WatchGitFixture()
    try FileManager.default.removeItem(at: fixture.store.directory)

    let initial = try stateTestProcess(
      root: fixture.root, arguments: ["instruction-list", ""], functionalSync: true)
    defer { terminateProcess(initial) }
    try finishProcesses([initial], root: fixture.root)
    let listingResult = fixture.root.appendingPathComponent("listing-finished")
    #expect(try String(contentsOf: listingResult, encoding: .utf8) == "rule")
    #expect(!exists(fixture.store.directory))
    #expect(!exists(fixture.store.cacheDirectory))
    try FileManager.default.removeItem(at: listingResult)

    let ready = try ProcessSignal(at: fixture.root.appendingPathComponent("archive-ready"))
    let release = try ProcessSignal(at: fixture.root.appendingPathComponent("archive-release"))
    let bin = fixture.root.appendingPathComponent("bin")
    try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: false)
    let git = bin.appendingPathComponent("git")
    try Data(
      """
      #!/bin/sh
      /usr/bin/git "$@" || exit "$?"
      root=${0%/bin/git}
      for argument in "$@"; do
        if [ "$argument" = archive ] && [ ! -e "$root/archive-paused" ]; then
          touch "$root/archive-paused"
          printf '%s\\n' ready > "$root/archive-ready"
          read -r released < "$root/archive-release"
        fi
      done
      """.utf8
    ).write(to: git)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: git.path)
    let path = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
    let listing = try stateTestProcess(
      root: fixture.root, arguments: ["instruction-list", ""], functionalSync: true,
      environment: ["PATH": bin.path + ":" + path])
    defer {
      try? release.send("release")
      terminateProcess(listing)
    }
    #expect(try ready.receive() == "ready")
    #expect(listing.isRunning)
    #expect(!exists(listingResult))
    #expect(!exists(fixture.store.directory))
    #expect(!exists(fixture.store.cacheDirectory))

    let writer = try stateTestProcess(
      root: fixture.root, arguments: ["watch-subscribe", ""], functionalSync: true)
    defer { terminateProcess(writer) }
    try finishProcesses([writer], root: fixture.root)
    #expect(listing.isRunning)
    #expect(!exists(listingResult))
    #expect(exists(fixture.root.appendingPathComponent("writer-finished")))
    #expect(try fixture.store.loadWatch().sources[fixture.id]?.seen == .revision(fixture.head()))
    #expect(try fixture.watchRefs() == [fixture.head()])
    #expect(try gitLocks(fixture).isEmpty)
    let published = try FileHash.folderHash(fixture.store.directory)

    try release.send("release")
    try finishProcesses([listing], root: fixture.root)
    #expect(try String(contentsOf: listingResult, encoding: .utf8) == "rule")
    #expect(try FileHash.folderHash(fixture.store.directory) == published)
    #expect(try fixture.store.loadWatch().sources[fixture.id]?.seen == .revision(fixture.head()))
    #expect(try fixture.watchRefs() == [fixture.head()])
    #expect(try gitLocks(fixture).isEmpty)
  }

  private func gitLocks(_ fixture: WatchGitFixture) throws -> [String: Data] {
    let directory = fixture.store.cacheDirectory.appendingPathComponent("mirrors")
    let entries = try #require(
      FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil))
    var result: [String: Data] = [:]
    for case let entry as URL in entries where entry.lastPathComponent.hasSuffix(".lock") {
      result[entry.path] = try Data(contentsOf: entry)
    }
    return result
  }

  private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
}
