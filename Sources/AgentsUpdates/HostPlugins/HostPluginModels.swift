import AgentsCore
import Foundation

public enum HostPluginDrift: String, Codable, Sendable {
  case current, missing, enablement, content, unsupported, unverified
}

public enum HostPluginOutcome: String, Codable, Sendable {
  case installed, updated, enabled, disabled, unchanged, unsupported, cliUnavailable, authRequired,
    timeout,
    failed
}

public struct HostPluginStatus: Codable, Equatable, Sendable {
  public let agent: AgentID
  public let scope: InstallScope
  public let claudeScope: ClaudePluginScope?
  public let name: String
  public let pluginId: String?
  public let desiredEnabled: Bool?
  public let installed: Bool?
  public let explicitEnabled: Bool?
  public let effectiveEnabled: Bool?
  public let locations: [URL]
  public let drift: HostPluginDrift
  public let diagnostic: String?
}

public struct HostPluginConfigurationChange: Codable, Equatable, Sendable {
  public let file: URL
  public let key: [String]
  public let before: HostPluginConfigurationValue?
  public let after: HostPluginConfigurationValue
}

/// The value or operation for one plugin-owned setting in a sync plan.
public enum HostPluginConfigurationValue: Codable, Equatable, Sendable {
  case boolean(Bool)
  case string(String)
  case remove
  case strings([String])
  case appendPath(String)
}

public struct HostPluginFileChange: Codable, Equatable, Sendable {
  public enum Action: String, Codable, Equatable, Sendable {
    case copy, remove
  }

  public let action: Action
  public let source: URL?
  public let destination: URL

  public init(action: Action, source: URL? = nil, destination: URL) {
    self.action = action
    self.source = source
    self.destination = destination
  }
}

public struct HostPluginPreview: Codable, Equatable, Sendable {
  public let status: HostPluginStatus
  /// Each array starts with the executable, followed by its arguments.
  public let commands: [[String]]
  public let configurationChanges: [HostPluginConfigurationChange]
  public let fileChanges: [HostPluginFileChange]

  public init(
    status: HostPluginStatus, commands: [[String]],
    configurationChanges: [HostPluginConfigurationChange], fileChanges: [HostPluginFileChange] = []
  ) {
    self.status = status
    self.commands = commands
    self.configurationChanges = configurationChanges
    self.fileChanges = fileChanges
  }

  private enum CodingKeys: String, CodingKey {
    case status, commands, configurationChanges, fileChanges
  }

  public init(from decoder: any Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      status: try values.decode(HostPluginStatus.self, forKey: .status),
      commands: try values.decode([[String]].self, forKey: .commands),
      configurationChanges: try values.decode(
        [HostPluginConfigurationChange].self, forKey: .configurationChanges),
      fileChanges: try values.decodeIfPresent([HostPluginFileChange].self, forKey: .fileChanges)
        ?? [])
  }
}

public struct HostPluginSyncResult: Codable, Equatable, Sendable {
  public let preview: HostPluginPreview
  public let status: HostPluginStatus
  /// Nil for a dry run.
  public let outcome: HostPluginOutcome?
  public let commandsRun: [[String]]
  public let diagnostic: String?
}

public enum HostPluginCommandResult: Equatable, Sendable {
  case success, cliUnavailable, authRequired, timeout, failed
}

public protocol HostPluginCommandRunner: Sendable {
  func run(argv: [String], environment: RuntimeEnvironment) async -> HostPluginCommandResult
}
