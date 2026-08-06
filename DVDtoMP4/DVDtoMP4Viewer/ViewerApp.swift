import SwiftUI

// The remote viewer. Read-only by construction — it talks to LibraryServer,
// which has no route that mutates anything, so nothing here can rip, rename or
// delete. The Mac stays the only writer.

@main
struct ViewerApp: App {
    @State private var client = LibraryClient()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(client)
        }
    }
}

struct RootView: View {
    @Environment(LibraryClient.self) private var client
    @State private var showingSettings = false

    var body: some View {
        NavigationStack {
            Group {
                if !client.isConfigured {
                    ConnectView()
                } else {
                    LibraryGridView()
                }
            }
            .navigationTitle("DVD Library")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showingSettings = true } label: {
                        Image(systemName: "gearshape")
                    }
                }
            }
            .sheet(isPresented: $showingSettings) {
                NavigationStack {
                    ConnectView()
                        .navigationTitle("Connection")
                        .toolbar {
                            ToolbarItem(placement: .topBarTrailing) {
                                Button("Done") { showingSettings = false }
                            }
                        }
                }
            }
        }
        .task {
            if client.isConfigured { await client.reload() }
        }
    }
}
