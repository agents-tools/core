import AgentsCore
import Foundation

package enum FixtureGit {
  package static func initialize(_ directory: URL, branch: String = "main") throws {
    let config = directory.appendingPathComponent(".git/config")
    guard !FileManager.default.fileExists(atPath: config.path) else { return }
    _ = try ProcessRunner.run(
      "/usr/bin/env", arguments: ["git", "init", "--initial-branch=\(branch)", directory.path])
    let file = try FileHandle(forWritingTo: config)
    defer { try? file.close() }
    try file.seekToEnd()
    try file.write(
      contentsOf: Data(
        """

        [user]
          name = Fixture
          email = fixture@example.invalid
        [maintenance]
          auto = false
        [gc]
          auto = 0

        """.utf8))
  }

  @discardableResult
  package static func run(_ directory: URL, _ arguments: [String]) throws -> String {
    try ProcessRunner.run("/usr/bin/env", arguments: ["git", "-C", directory.path] + arguments)
      .stdout.trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

package func initGitRepo(_ directory: URL) throws {
  try FixtureGit.initialize(directory, branch: "master")
  try FixtureGit.run(directory, ["add", "."])
  try FixtureGit.run(directory, ["commit", "-m", "initial"])
}

package func gitHead(_ directory: URL) throws -> String {
  try FixtureGit.run(directory, ["rev-parse", "HEAD"])
}
