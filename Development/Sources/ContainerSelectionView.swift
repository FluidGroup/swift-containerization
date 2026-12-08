import Containerization
import SwiftUI

/// Lists retained containers to open or end, and creates a new one for a chosen environment.
struct ContainerSelectionView: View {

  let runtime: ContainerRuntime
  @Binding var selectedID: String?

  @State private var environment: DemoEnvironment = .production
  @State private var isCreating = false
  @Environment(\.openWindow) private var openWindow
  @Environment(\.supportsMultipleWindows) private var supportsMultipleWindows

  var body: some View {
    Form {
      Section {
        if runtime.entries.isEmpty {
          Text("No containers yet. Create one below.")
            .foregroundStyle(.secondary)
        } else {
          ForEach(runtime.entries) { entry in
            HStack {
              SessionRow(entry: entry)
              Button("Open") {
                selectedID = entry.id.rawValue
              }
              .buttonStyle(.borderedProminent)
              Menu {
                if supportsMultipleWindows {
                  Button("Open in New Window", systemImage: "macwindow.badge.plus") {
                    openWindow(value: entry.id.rawValue)
                  }
                }
                Button("End", systemImage: "trash", role: .destructive) {
                  Task {
                    try? await runtime.retire(entry.id)
                  }
                }
              } label: {
                Image(systemName: "ellipsis.circle")
              }
              .menuStyle(.button)
              .buttonStyle(.borderless)
              .fixedSize()
            }
          }
        }
      } header: {
        Text("Saved Containers")
      }

      Section {
        Picker("Environment", selection: $environment) {
          ForEach(DemoEnvironment.allCases, id: \.self) { environment in
            Text(environment.rawValue.capitalized).tag(environment)
          }
        }
        Button("Create Container") {
          create()
        }
        .disabled(isCreating)
      } header: {
        Text("New Container")
      } footer: {
        Text("Each container has its own directory, UserDefaults, and Keychain items. Sign in after opening it.")
      }
    }
    .formStyle(.grouped)
    .navigationTitle("Containers")
  }

  private func create() {
    isCreating = true
    Task {
      defer {
        isCreating = false
      }
      let context = try await runtime.create(SessionUIContext.self, configuration: .init(environment: environment))
      selectedID = context.scope.id.rawValue
    }
  }

}

private struct SessionRow: View {

  let entry: ContainerRuntime.Entry

  var body: some View {
    HStack {
      VStack(alignment: .leading) {
        Text(environment)
        Text(String(entry.id.rawValue.prefix(8)))
          .font(.caption.monospaced())
          .foregroundStyle(.secondary)
      }
      Spacer()
      Text(status)
        .font(.caption)
        .foregroundStyle(.secondary)
    }
  }

  private var environment: String {
    let configuration = try? entry.configuration(as: SessionUIContext.Configuration.self)
    return configuration?.environment.rawValue.capitalized ?? "Unknown"
  }

  private var status: String {
    switch entry.phase {
    case .idle:
      "Not started"
    case .starting:
      "Starting"
    case .running:
      switch entry.instance(as: SessionUIContext.self)?.authentication ?? .signedOut {
      case .signedOut:
        "Signed out"
      case .signingIn:
        "Signing in"
      case .signedIn(let account):
        account
      }
    case .failed:
      "Failed"
    case .retiring:
      "Closing"
    }
  }

}
