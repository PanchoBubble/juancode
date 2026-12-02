import SwiftUI

struct AssistantAccessView: View {
    let access: AssistantAccess
    let pairing: Pairing
    @Environment(\.dismiss) private var dismiss
    @State private var payload = ""
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Assistant access for this Mac") {
                    Text(pairing.server.host ?? "Paired Mac")
                    Text("On this Mac, open Settings → Phone → Assistant. Explicitly grant this phone access, then scan the separate Assistant QR here. Terminal pairing alone does not authorize Assistant.")
                    QRScanner { payload = $0 }.frame(height: 220)
                    SecureField("Or paste Assistant grant JSON", text: $payload)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button("Authorize Assistant on this phone") {
                        do {
                            try access.install(payload, pairing: pairing)
                            payload = ""; dismiss()
                            Task { await access.resumeLink() }
                        } catch { self.error = "Grant refused. Use the separate Assistant QR from this paired Mac's HTTPS origin." }
                    }.disabled(payload.isEmpty)
                }
                if !access.bindings.isEmpty {
                    Section("Authorized Macs") {
                        ForEach(access.bindings, id: \.grant.macId) { binding in
                            Button(binding.server.host ?? "Paired Mac") {
                                access.select(binding.grant.macId); dismiss()
                            }
                            Button("Forget Assistant access", role: .destructive) { access.forget(binding.grant.macId) }
                        }
                        Text("Forget removes this phone's grant and in-memory data. Revoke on the Mac to invalidate any copy of the grant.")
                    }
                }
                if let error { Text(error).foregroundStyle(.red) }
                if let error = access.error { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle("Assistant access")
            .toolbar { Button("Done") { dismiss() } }
        }
    }
}
