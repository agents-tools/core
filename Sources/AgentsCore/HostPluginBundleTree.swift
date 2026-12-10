import Crypto
import Foundation

/// A host's logical copy expands internal links. This comparison is not a persisted source hash.
package enum HostPluginBundleTree {
  /// Owns a private logical copy with no links back to the source. The caller removes it.
  package struct Snapshot {
    package let url: URL
    package let digest: Data
    fileprivate let workspace: DirectoryHandle

    package func remove() throws {
      try PrivateSourceRecovery.removeWorkspace(workspace)
    }
  }

  package static func digest(at url: URL, physicalPath: String) throws -> Data {
    try collect(at: url, physicalPath: physicalPath, copyingTo: nil)
  }

  package static func stage(at url: URL, physicalPath: String) throws -> Snapshot {
    let workspace = try PrivateSourceRecovery.makeWorkspace(prefix: "agents-host-plugin-")
    do {
      let destination = try workspace.makeDirectory(url.lastPathComponent, syncParent: false)
      let digest = try collect(at: url, physicalPath: physicalPath, copyingTo: destination)
      return Snapshot(url: destination.url, digest: digest, workspace: workspace)
    } catch {
      try? PrivateSourceRecovery.removeWorkspace(workspace)
      throw error
    }
  }

  private static func collect(
    at url: URL, physicalPath: String, copyingTo destination: DirectoryHandle?
  ) throws -> Data {
    let root = try DirectoryHandle.readDirectory(at: URL(fileURLWithPath: physicalPath))
    let rootSpellings = [physicalPath, url.path]
    var tree = SHA256()
    var active = Set<FileObjectIdentity>()
    var remaining = 100_000

    func collect(_ directories: [DirectoryHandle], into destination: DirectoryHandle?, depth: Int)
      throws
    {
      try Task.checkCancellation()
      let directory = directories.last!
      guard depth <= maximumDepth, let before = try directory.info("."),
        active.insert(FileObjectIdentity(before)).inserted
      else { throw CoreError.unsafePath("Plugin bundle directory cycle or excessive depth.") }
      defer { active.remove(FileObjectIdentity(before)) }

      let names = try directory.names(maximumCount: remaining)
      remaining -= names.count
      for name in names {
        try Task.checkCancellation()
        let entry = try resolve(
          name, from: directories, rootSpellings: rootSpellings, remaining: &remaining)
        tree.update(data: Data(name.utf8))
        tree.update(data: Data([0]))
        switch entry {
        case .directory(let child):
          tree.update(data: Data([1]))
          let output = try destination?.makeDirectory(name, syncParent: false)
          try collect(child, into: output, depth: depth + 1)
        case .file(let parent, let referent, let info):
          let executable = info.st_mode & 0o111
          tree.update(data: Data([executable != 0 ? 3 : 2]))
          guard let size = Int(exactly: info.st_size), size >= 0 else {
            throw CoreError.invalidState("Invalid plugin bundle file size.")
          }
          let output = try destination.map {
            try snapshotFile(name, in: $0, executable: executable)
          }
          defer { try? output?.close() }
          var content = SHA256()
          let read = try parent.readChunks(referent, matching: info, maximumBytes: size) {
            try Task.checkCancellation()
            content.update(bufferPointer: $0)
            try output?.write(contentsOf: Data($0))
          }
          guard read == size else {
            throw CoreError.invalidState("Plugin bundle file changed while reading.")
          }
          tree.update(data: Data(content.finalize()))
        }
      }
      guard let after = try directory.info("."), DirectoryHandle.sameGeneration(before, after)
      else { throw CoreError.invalidState("Plugin bundle directory changed while reading.") }
      tree.update(data: Data([0]))
    }

    try collect([root], into: destination, depth: 0)
    return Data(tree.finalize())
  }

  private static func snapshotFile(
    _ name: String, in directory: DirectoryHandle, executable: mode_t
  )
    throws -> FileHandle
  {
    let file = openat(
      directory.descriptor, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard file >= 0 else {
      throw FileSystem.posixError(
        errno, at: directory.url.appendingPathComponent(name),
        otherwise: .invalidState("Cannot stage plugin bundle file: \(name)"))
    }
    guard fchmod(file, 0o600 | executable) == 0 else {
      let error = errno
      close(file)
      throw FileSystem.posixError(
        error, at: directory.url.appendingPathComponent(name),
        otherwise: .invalidState("Cannot set staged plugin bundle file permissions: \(name)"))
    }
    return FileHandle(fileDescriptor: file, closeOnDealloc: true)
  }

  private static let maximumDepth = 64

  private enum Entry {
    case directory([DirectoryHandle])
    case file(DirectoryHandle, String, stat)
  }

  private static func resolve(
    _ name: String, from ancestors: [DirectoryHandle], rootSpellings: [String], remaining: inout Int
  ) throws -> Entry {
    var directories = ancestors
    var pending = [name]
    var links = 0
    while let component = pending.popLast() {
      if component == "." { continue }
      if component == ".." {
        guard directories.count > 1 else {
          throw CoreError.unsafePath("Plugin bundle link leaves its root.")
        }
        directories.removeLast()
        continue
      }
      let parent = directories.last!
      guard let info = try parent.info(component) else {
        throw CoreError.unsafePath("Plugin bundle link has a missing referent.")
      }
      switch info.st_mode & S_IFMT {
      case S_IFDIR:
        guard directories.count <= maximumDepth else {
          throw CoreError.unsafePath("Plugin bundle directory depth exceeds its limit.")
        }
        try directories.append(parent.child(component, matching: info))
      case S_IFREG where pending.isEmpty:
        return .file(parent, component, info)
      case S_IFLNK:
        links += 1
        guard links <= 40,
          let path = String(data: try parent.readLinkData(component), encoding: .utf8),
          let after = try parent.info(component), DirectoryHandle.sameGeneration(info, after)
        else { throw CoreError.unsafePath("Plugin bundle link is invalid, cyclic, or changed.") }
        var relative = path.utf8[...]
        if relative.first == UInt8(ascii: "/") {
          guard let root = rootSpellings.first(where: { PathSafety.isContained(path, in: $0) })
          else { throw CoreError.unsafePath("Plugin bundle link leaves its root.") }
          relative = relative.dropFirst(root.utf8.count)
          directories = [ancestors[0]]
        }
        let components = relative.split(separator: UInt8(ascii: "/"))
        guard components.count <= remaining else {
          throw CoreError.unsafePath("Plugin bundle link expansion exceeds the entry limit.")
        }
        remaining -= components.count
        // A trailing slash requires a directory, even when the last component is a link.
        if path.utf8.last == UInt8(ascii: "/") { pending.append(".") }
        pending += components.reversed().map {
          String(decoding: $0, as: UTF8.self)
        }
      default:
        throw CoreError.unsafePath("Plugin bundle contains an unsupported filesystem entry.")
      }
    }
    return .directory(directories)
  }
}
