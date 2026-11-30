import CPlatform
import Dispatch
import Foundation
import Synchronization

/// The pathname is scoped by the physical settings parent. Keep the lock file in place
/// so successive commands and transactions always contend on the same inode.
final class CodexHostCommandLock: Sendable {
  private static let directoryName = ".agents-host-commands"
  private let descriptor: Atomic<Int32>

  private init(descriptor: Int32) { self.descriptor = Atomic(descriptor) }

  deinit { release() }

  func release() {
    let open = descriptor.exchange(-1, ordering: .relaxed)
    if open >= 0 { close(open) }
  }

  static func acquire(for target: URL, wait: Bool) throws -> CodexHostCommandLock {
    let url = target.deletingLastPathComponent()
    let parent: DirectoryHandle
    do {
      parent = try DirectoryHandle(at: url, reportMissing: true)
    } catch CoreError.notFound {
      do {
        parent = try DirectoryHandle(at: url, create: true)
      } catch {
        // A concurrent first writer may have created the settings parent.
        guard let existing = try? DirectoryHandle(at: url) else { throw error }
        parent = existing
      }
    }
    _ = try FileAccessEvidence.requireNonReplaceableDirectory(
      descriptor: parent.descriptor, protectingOwner: geteuid())
    if mkdirat(parent.descriptor, directoryName, 0o700) != 0, errno != EEXIST {
      throw FileSystem.posixError(
        errno, at: url.appendingPathComponent(directoryName),
        otherwise: .invalidState("cannot create the Codex host command lock directory"))
    }
    let directory = try parent.child(directoryName)
    let directoryAccess = try FileAccessEvidence.requirePrivate(descriptor: directory.descriptor)
    let name = target.lastPathComponent + ".lock"
    var descriptor: Int32
    repeat {
      descriptor = openat(
        directory.descriptor, name, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK,
        S_IRUSR | S_IWUSR)
    } while descriptor < 0 && errno == EINTR
    guard descriptor >= 0 else {
      throw FileSystem.posixError(
        errno, at: directory.url.appendingPathComponent(name),
        otherwise: .invalidState("cannot open the Codex host command lock"))
    }
    let lock = CodexHostCommandLock(descriptor: descriptor)
    let access = try FileAccessEvidence.requirePrivate(descriptor: descriptor)
    guard access.identity.kind == S_IFREG else {
      throw CoreError.unsafePath("the Codex host command lock must be a regular file")
    }
    let mode = wait ? LOCK_EX : LOCK_EX | LOCK_NB
    while platform_flock(descriptor, mode) != 0 {
      let failure = errno
      if failure == EINTR { continue }
      if !wait, failure == EWOULDBLOCK || failure == EAGAIN {
        throw CoreError.invalidState(
          "a host plugin command is currently modifying this configuration; retry after it completes"
        )
      }
      throw CoreError.invalidState("cannot acquire the Codex host command lock")
    }
    guard try parent.info(directoryName).map(FileObjectIdentity.init) == directoryAccess.identity,
      try directory.info(name).map(FileObjectIdentity.init) == access.identity
    else { throw CoreError.invalidState("the Codex host command lock changed") }
    try access.validate(descriptor: descriptor)
    return lock
  }

  /// Blocking advisory lock acquisition must not occupy a Swift cooperative executor thread.
  static func acquireForHost(_ targets: [URL]) async throws -> [CodexHostCommandLock] {
    try await withCheckedThrowingContinuation { continuation in
      DispatchQueue.global().async {
        continuation.resume(
          with: Result {
            try targets.map { try acquire(for: $0, wait: true) }
          })
      }
    }
  }
}
