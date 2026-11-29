import SwiftUI

struct RemoteEditorPanel: View {
    @ObservedObject var server: RemoteEditorServer
    let store: ProjectStore
    let project: Project
    let close: () -> Void
    @State private var copied = false

    var body: some View {
        List {
            Section {
                if let peer = server.peer {
                    Label("Connected to \(peer)", systemImage: "network").foregroundStyle(.mint)
                    Button("Disconnect", role: .destructive) { server.stop(); close() }
                } else if server.running {
                    if server.address.isEmpty {
                        ProgressView("Starting server…")
                    } else {
                        Text(server.address + "/get-api-doc").font(.callout.monospaced()).textSelection(.enabled).accessibilityIdentifier("remote.address")
                        Button {
                            UIPasteboard.general.string = server.instructions; copied = true
                        } label: { Label(copied ? "Instructions copied" : "Copy instructions", systemImage: copied ? "checkmark" : "doc.on.doc") }
                        .accessibilityIdentifier("remote.copy")
                        Text("Paste the instructions into your agent on a computer connected to the same Wi-Fi. Approve its request here.")
                            .foregroundStyle(.secondary)
                        DisclosureGroup("Connection details") {
                            Text(server.pin).font(.caption.monospaced()).textSelection(.enabled)
                                .accessibilityLabel(server.pin).accessibilityIdentifier("remote.fingerprint")
                        }
                        Button("Stop server", role: .destructive) { server.stop() }
                    }
                } else {
                    Text("Let a computer edit “\(project.title)” while YouRec is open. You approve the connection on this device.")
                    Button("Enable AI Server") { copied = false; server.start(store: store, project: project) }
                        .accessibilityIdentifier("remote.enable")
                }
                if let error = server.error { Text(error).foregroundStyle(.orange) }
            }
        }.navigationTitle("AI Server").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done", action: close) } }
            .alert("Allow remote editing?", isPresented: Binding(get: { server.pending != nil }, set: { _ in })) {
                Button("Decline", role: .cancel) { server.approve(false) }
                Button("Allow") { server.approve(true); close() }.accessibilityIdentifier("remote.allow")
            } message: { Text("The computer at \(server.pending ?? "") wants to inspect and edit “\(project.title)” and copies it creates during this session.") }
            .onDisappear { if server.peer == nil && server.running { server.stop() } }
    }
}
