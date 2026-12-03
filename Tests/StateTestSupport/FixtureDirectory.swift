import Foundation

/// Separate workers' fixture churn from the system temporary directory and from
/// fixture parents in other buckets. Each fixture still owns its own cleanup.
package enum FixtureDirectory {
  private static let bucketCount = 16
  private static let root: URL? = {
    var template = FileManager.default.temporaryDirectory.appendingPathComponent("at.XXXXXX")
      .path.utf8CString
    guard
      let directory = template.withUnsafeMutableBufferPointer({ buffer in
        mkdtemp(buffer.baseAddress!).map { String(cString: $0) }
      })
    else { return nil }
    let url = URL(fileURLWithPath: directory, isDirectory: true)
    do {
      for index in 0..<bucketCount {
        try FileManager.default.createDirectory(
          at: url.appendingPathComponent(String(index), isDirectory: true),
          withIntermediateDirectories: false)
      }
    } catch {
      removeBuckets(at: url)
      return nil
    }
    guard atexit({ FixtureDirectory.cleanup() }) == 0 else {
      removeBuckets(at: url)
      return nil
    }
    return url
  }()

  package static func path(prefix: String = "") throws -> URL {
    guard let root else { throw CocoaError(.fileWriteUnknown) }
    let id = UUID()
    let bucket = root.appendingPathComponent(
      String(Int(id.uuid.0) % bucketCount), isDirectory: true)
    return bucket.appendingPathComponent(prefix + id.uuidString)
  }

  private static func cleanup() {
    if let root { removeBuckets(at: root) }
  }

  private static func removeBuckets(at root: URL) {
    for index in 0..<bucketCount {
      _ = rmdir(root.appendingPathComponent(String(index)).path)
    }
    _ = rmdir(root.path)
  }
}
