import Foundation

enum ContainerState: String, Codable {
  case active
  case pendingRemoval
}

/// Cleanup needs only the state, even if the app can no longer decode the configuration.
/// A missing key identifies a legacy record. Reject unknown or malformed states.
struct ContainerMetadataHeader: Decodable {
  let state: ContainerState

  private enum CodingKeys: CodingKey { case state }

  init(from decoder: any Decoder) throws {
    let keys = try decoder.container(keyedBy: CodingKeys.self)
    state = keys.contains(.state) ? try keys.decode(ContainerState.self, forKey: .state) : .active
  }
}

/// One atomic record per container.
struct ContainerMetadata<Configuration: Codable>: Codable {
  let createdAt: Date
  let configuration: Configuration
  let state: ContainerState

  init(createdAt: Date, configuration: Configuration, state: ContainerState) {
    self.createdAt = createdAt
    self.configuration = configuration
    self.state = state
  }

  init(from decoder: any Decoder) throws {
    let keys = try decoder.container(keyedBy: CodingKeys.self)
    state = try ContainerMetadataHeader(from: decoder).state
    createdAt = try keys.decode(Date.self, forKey: .createdAt)
    configuration = try keys.decode(Configuration.self, forKey: .configuration)
  }
}
