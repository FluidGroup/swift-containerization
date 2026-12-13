import Containerization
import SwiftUI

/// Lists retained containers to open or end, and creates a new one for a chosen environment.
struct ContainerSelectionView: View {

  let runtime: ContainerRuntime<SessionUIContext>
  @Binding var selectedID: String?
  @Environment(ContainerAlerts.self) private var alerts

  @State private var environment: DemoEnvironment = .production
  @State private var isCreating = false

  var body: some View {
    List(selection: $selectedID) {
      Section {
        if runtime.entries.isEmpty {
          Text("No containers yet. Create one below.")
            .foregroundStyle(.secondary)
        } else {
          ForEach(runtime.entries) { entry in
            NavigationLink(value: entry.id.rawValue) {
              SessionRow(entry: entry)
            }
            .contextMenu {
              ContainerActions(runtime: runtime, entry: entry, selectedID: $selectedID)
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
        .pickerStyle(.menu)
        Button("Create Container") {
          create()
        }
        .disabled(isCreating)
      } header: {
        Text("New Container")
      } footer: {
        Text("Each container has its own directory, SwiftData store, and UserDefaults suite. Sign in after opening it.")
      }
    }
    .listStyle(.sidebar)
    .navigationTitle("Containers")
  }

  private func create() {
    isCreating = true
    Task { [alerts] in
      defer {
        isCreating = false
      }
      do {
        let entry = try await runtime.create(.init(environment: environment))
        selectedID = entry.id.rawValue
      } catch {
        alerts.show(error)
      }
    }
  }

}

struct ContainerActions: View {

  let runtime: ContainerRuntime<SessionUIContext>
  let entry: ContainerRuntime<SessionUIContext>.Entry
  @Binding var selectedID: String?
  @Environment(ContainerAlerts.self) private var alerts

  @Environment(\.openWindow) private var openWindow
  @Environment(\.supportsMultipleWindows) private var supportsMultipleWindows

  var body: some View {
    if case .shutdownFailed = entry.phase {
      Button("Retry Shutdown", systemImage: "arrow.clockwise", action: retire)
    } else {
      if supportsMultipleWindows {
        Button("Open in New Window", systemImage: "macwindow.badge.plus") {
          openWindow(value: entry.id.rawValue)
        }
      }
      Button("End Container", systemImage: "trash", role: .destructive, action: retire)
    }
  }

  private func retire() {
    Task { [alerts] in
      do {
        try entry.instance?.saveChanges()
        try await runtime.retire(entry.id)
        if selectedID == entry.id.rawValue {
          selectedID = nil
        }
      } catch {
        alerts.show(error)
      }
    }
  }

}

private struct SessionRow: View {

  let entry: ContainerRuntime<SessionUIContext>.Entry

  var body: some View {
    HStack {
      VStack(alignment: .leading) {
        Text(entry.configuration.environment.rawValue.capitalized)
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

  private var status: String {
    switch entry.phase {
    case .idle:
      "Not started"
    case .starting:
      "Starting"
    case .running(let context):
      switch context.authentication {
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
    case .shutdownFailed:
      "Shutdown failed"
    }
  }

}
