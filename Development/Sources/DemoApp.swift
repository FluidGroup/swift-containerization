import Containerization
import SwiftUI

@main
struct DemoApp: App {

  @State private var appContext = AppUIContext()

  var body: some Scene {
    WindowGroup(for: String.self) { $selectedID in
      SceneRootView(appContext: appContext, selectedID: $selectedID)
    }
  }

}

/// The process-wide owner. Scenes share its runtime; each scene keeps its own selection.
@MainActor
@Observable
final class AppUIContext {

  let runtime: ContainerRuntime<SessionUIContext>
  private(set) var isReady = false

  init() {
    self.runtime = .init(
      rootDirectory: .applicationSupport("Sessions"),
      namespace: "app.fluidgroup.ContainerRuntimeDemo"
    ) { context in
      try SessionUIContext(services: SessionServices(containerContext: context))
    }
  }

  /// The runtime shares overlapping calls. Scenes opened later can skip bootstrap entirely.
  func bootstrap() async {
    guard !isReady else {
      return
    }

    do {
      try await runtime.bootstrap()
    } catch {
      print("Bootstrap failed: \(error)")
    }
    isReady = true
  }

}
