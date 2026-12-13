@testable import Containerization
import Foundation
import Testing

@Suite
struct ContainerRootDirectoryTests {

  @Test
  func applicationSupportKeepsThePathInsideApplicationSupport() {
    let root = ContainerRootDirectory.applicationSupport("com.example.app/Sessions")

    #expect(root.url.path == URL.applicationSupportDirectory.path + "/com.example.app/Sessions")
  }

}
