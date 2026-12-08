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

  let runtime: ContainerRuntime
  private(set) var isReady = false

  @ObservationIgnored private var bootstrapTask: Task<Void, Never>?

  init() {
    self.runtime = .init(
      store: .init(rootDirectory: .applicationSupportDirectory.appending(path: "Sessions", directoryHint: .isDirectory)),
      namespace: "app.fluidgroup.ContainerRuntimeDemo"
    )
  }

  /// Every scene calls this; the first call does the work and the rest wait for it.
  func bootstrap() async {
    if let bootstrapTask {
      return await bootstrapTask.value
    }

    let task = Task {
      do {
        try await runtime.bootstrap()
        if runtime.entries.isEmpty {
          _ = try await runtime.create(SessionUIContext.self, configuration: .init(environment: .production))
        }
      } catch {
        print("Bootstrap failed: \(error)")
      }
      isReady = true
    }
    bootstrapTask = task
    await task.value
  }

}
