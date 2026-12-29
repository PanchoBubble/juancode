import Foundation
import JuancodeCore
import SwiftUI

/// `pnpm dev:app` only (juancode-vyae.6): the watcher parks a finished build instead of
/// relaunching mid-typing, and creates the file named by `JUANCODE_DEV_RELAUNCH_FILE`.
/// While it exists this banner offers the relaunch; the click exits with 75, which the
/// watcher (scripts/watch-app.mjs) reads as "launch the parked build now".
struct DevRelaunchBanner: View {
    private static let readyFile = ProcessInfo.processInfo.environment["JUANCODE_DEV_RELAUNCH_FILE"]
    @State private var ready = false

    var body: some View {
        if let path = Self.readyFile {
            // Not a Group: with no child it never starts the task; the poll must run while hidden.
            ZStack {
                if ready {
                    HStack(spacing: 10) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                        Text("New build ready")
                        Button("Relaunch") { exit(75) }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                    }
                    .font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity)
                }
            }
            .task {
                while !Task.isCancelled {
                    ready = FileManager.default.fileExists(atPath: path)
                    await Nap.duration(.seconds(3))
                }
            }
        }
    }
}
