import AppKit
import SwiftUI

struct TerminalHelperSettingsSection: View {
    @Bindable var localAPI: LocalUsageServer
    @Bindable var commandLineTool: CommandLineToolInstaller

    var body: some View {
        Section {
            Toggle(isOn: $localAPI.isEnabled) {
                SettingsTitle(
                    title: L10n.settings("Local HTTP API"),
                    info: L10n.settings(
                        "Lets other apps on this Mac read usage at 127.0.0.1:6736. Turning this off closes existing connections and keeps the CLI available."
                    )
                )
            }
            if localAPI.listenFailed {
                SettingsNote(
                    L10n.settings("The local API could not start. Check port 6736, then turn the API off and back on.")
                )
            }
            LabeledContent {
                if commandLineTool.isVerifying {
                    Text(L10n.settings("Verifying…"))
                        .foregroundStyle(.secondary)
                } else {
                    switch commandLineTool.status {
                    case .installed:
                        Button(L10n.settings("Uninstall")) { commandLineTool.isConfirmingRemoval = true }
                    case .notInstalled:
                        Button(L10n.settings("Install…")) { Task { await commandLineTool.install() } }
                    case .conflict:
                        Text(L10n.settings("Unavailable"))
                            .foregroundStyle(.secondary)
                    }
                }
            } label: {
                SettingsTitle(
                    title: L10n.settings("Terminal Helper"),
                    info: L10n.settings("Adds a global egasu command agents can use to monitor limits.")
                )
            }
        } header: {
            Text(L10n.settings("Developer Tools"))
        } footer: {
            if let errorMessage = commandLineTool.errorMessage {
                SettingsNote(errorMessage)
            } else if commandLineTool.status == .conflict {
                SettingsNote(
                    L10n.settings("%@ already exists and wasn't installed by egasu.", commandLineTool.destinationPath)
                )
            }
        }
        .alert(L10n.settings("Remove Terminal Helper?"), isPresented: $commandLineTool.isConfirmingRemoval) {
            Button(L10n.settings("Remove"), role: .destructive) { commandLineTool.uninstall() }
            Button(L10n.settings("Cancel"), role: .cancel) {}
        } message: {
            Text(L10n.settings("The egasu command will no longer work in Terminal."))
        }
        .onAppear { commandLineTool.refreshStatus() }
        .onDisappear { commandLineTool.isConfirmingRemoval = false }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            commandLineTool.refreshStatus()
        }
    }
}
