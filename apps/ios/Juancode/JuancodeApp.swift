import SwiftUI

@main
struct JuancodeApp: App {
    @State private var core: RemoteCore?
    @State private var devices: [Pairing] = []
    @State private var showingDevices = false
    @State private var addingDevice = false
    @State private var storageError: String?
    @AppStorage("lastSession") private var selected: String?

    var body: some Scene {
        WindowGroup {
            Group {
                if let core {
                    RootView(core: core, selected: $selected, manageDevices: { showingDevices = true })
                        .id(ObjectIdentifier(core))
                } else {
                    PairingView(onPaired: pair)
                }
            }
            .task {
                guard core == nil else { return }
                do {
                    devices = try PairingStore.load()
                    core = devices.first.map { RemoteCore(pairing: $0) }
                } catch { storageError = error.localizedDescription }
            }
            .sheet(isPresented: $showingDevices) {
                NavigationStack {
                    List {
                        ForEach(devices, id: \.server) { device in
                            Button { pair(device) } label: {
                                HStack {
                                    Text(device.server.host() ?? device.server.absoluteString)
                                    Spacer()
                                    if device.server == core?.pairing.server { Image(systemName: "checkmark") }
                                }
                            }
                            .swipeActions {
                                Button("Forget", role: .destructive) { forget(device) }
                            }
                        }
                        Button("Add device", systemImage: "plus") { addingDevice = true }
                    }
                    .navigationTitle("Devices")
                    .toolbar { Button("Done") { showingDevices = false } }
                    .sheet(isPresented: $addingDevice) {
                        NavigationStack {
                            PairingView(onPaired: pair)
                                .toolbar { Button("Cancel") { addingDevice = false } }
                        }
                    }
                }
            }
            .alert("Could not save devices", isPresented: Binding(
                get: { storageError != nil }, set: { if !$0 { storageError = nil } }
            )) {
                Button("OK") { storageError = nil }
            } message: { Text(storageError ?? "") }
            .onOpenURL(perform: open)
        }
    }

    private func open(_ url: URL) {
        if url.scheme == "juancode", url.host == "assistant" {
            Task { await AssistantAccess.shared.open(url) }
            return
        }
        if let pairing = Pairing(url: url) {
            pair(pairing)
        } else if url.scheme == "juancode", url.host() == "session", let id = url.pathComponents.dropFirst().first {
            if selected == id { core?.take(id) }
            selected = id
        }
    }

    private func pair(_ pairing: Pairing) {
        do {
            let saved = PairingStore.selecting(pairing, in: try PairingStore.load())
            try PairingStore.save(saved)
            devices = saved
            if core?.pairing != pairing { connect(pairing) }
            addingDevice = false
            showingDevices = false
        } catch { storageError = error.localizedDescription }
    }

    private func forget(_ pairing: Pairing) {
        do {
            let saved = try PairingStore.load().filter { $0.server != pairing.server }
            try PairingStore.save(saved)
            devices = saved
            if core?.pairing.server == pairing.server { connect(saved.first) }
            if saved.isEmpty { showingDevices = false }
        } catch { storageError = error.localizedDescription }
    }

    private func connect(_ pairing: Pairing?) {
        core?.stop()
        selected = nil
        core = pairing.map { RemoteCore(pairing: $0) }
    }
}
