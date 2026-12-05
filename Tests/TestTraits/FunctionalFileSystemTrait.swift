import StateTestSupport
import Testing

// Compiled by the test targets so StateTestProcess can link StateTestSupport on its own.
struct FunctionalFileSystemTrait: TestTrait, SuiteTrait, TestScoping {
  var isRecursive: Bool { true }

  func provideScope(
    for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void
  ) async throws {
    try await FunctionalFileSystem.run(function)
  }
}

extension Trait where Self == FunctionalFileSystemTrait {
  static var functionalFileSystem: Self { Self() }
}
