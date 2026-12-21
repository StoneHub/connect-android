import SwiftUI
import AppKit
import CoreImage.CIFilterBuiltins
#if DEBUG
import DevFeedback
#endif

final class AppDelegate: NSObject, NSApplicationDelegate {
    var onTerminate: (() -> Void)?
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationWillTerminate(_ notification: Notification) { onTerminate?() }
}

@main
enum Launcher {
    static func main() {
        // --status and --mcp never open a window; they answer on stdout and exit with their caller.
        let arguments = CommandLine.arguments
        if arguments.contains("--status") || arguments.contains("--mcp") {
            Task.detached { exit(await AgentBridge.runCommandLine(arguments)) }
            // The main run loop also carries the Bonjour browse that connect uses.
            while true { RunLoop.main.run(mode: .default, before: .distantFuture) }
        }
        ConnectAndroidApp.main()
    }
}

struct ConnectAndroidApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    private let resultURL: URL? = {
        let arguments = ProcessInfo.processInfo.arguments
        guard let flag = arguments.firstIndex(of: "--result-file"),
              arguments.indices.contains(flag + 1), arguments[flag + 1].hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: arguments[flag + 1])
    }()
    var body: some Scene {
        Window("Connect Android", id: "connect") {
            ConnectionView(delegate: delegate, resultURL: resultURL)
                .frame(width: 520, height: 580)
        }
        .windowResizability(.contentSize)
        .commands {
            CommandGroup(replacing: .newItem) {}
            #if DEBUG
            FeedbackCommands()
            #endif
        }
    }
}

struct ConnectionView: View {
    @StateObject private var engine: PairingEngine
    private let delegate: AppDelegate
    @State private var showingDetails = false
    @State private var showingQR = false

    init(delegate: AppDelegate, resultURL: URL?) {
        self.delegate = delegate
        _engine = StateObject(wrappedValue: PairingEngine(resultURL: resultURL))
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
            Divider()
            footer
        }
        .tagged("connection.content", "Connection window content")
        .task {
            delegate.onTerminate = { [weak engine] in engine?.stop() }
            engine.start()
        }
        .onDisappear { engine.stop() }
        .onChange(of: engine.pairingPhase) { _, newPhase in
            if newPhase == .succeeded {
                showingQR = false
                engine.cancelQRPairing()
            }
        }
        .sheet(isPresented: $showingQR, onDismiss: { engine.cancelQRPairing() }) {
            QRPairingSheet(engine: engine, isPresented: $showingQR)
        }
        .sheet(isPresented: $showingDetails) {
            DetailsSheet(log: engine.log, onChooseADB: {
                showingDetails = false
                chooseADB()
            }, isPresented: $showingDetails)
        }
        #if DEBUG
        .feedbackOverlay(appID: "com.monroestone.connectandroid", screen: "connection")
        #endif
    }

    private var header: some View {
        HStack(spacing: 12) {
            appIconView
            VStack(alignment: .leading, spacing: 2) {
                Text("Connect Android")
                    .font(.title2.bold())
                    .tagged("connection.title", "Window title")
                Text(engine.summaryText)
                    .font(.callout)
                    .foregroundStyle(engine.adbError != nil ? Color.orange : Color.secondary)
                    .lineLimit(1)
                    .tagged("connection.status", "Connection status")
            }
            Spacer(minLength: 8)
            Button {
                engine.refresh()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.circle)
            .disabled(engine.isPreparing || engine.isRefreshing)
            .accessibilityLabel("Refresh devices")
            .tagged("connection.refresh", "Refresh devices")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
    }

    @ViewBuilder
    private var appIconView: some View {
        if let icon = NSImage(named: NSImage.applicationIconName) {
            Image(nsImage: icon)
                .resizable()
                .scaledToFit()
                .frame(width: 38, height: 38)
                .accessibilityHidden(true)
        } else {
            Image(systemName: "iphone.radiowaves.left.and.right")
                .font(.system(size: 24, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .frame(width: 38, height: 38)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private var content: some View {
        if let error = engine.adbError {
            VStack(spacing: 16) {
                Spacer()
                Image(systemName: "wifi.exclamationmark")
                    .font(.system(size: 48))
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text(error)
                    .font(.body)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 28)
                HStack(spacing: 10) {
                    Button("Choose ADB…", action: chooseADB)
                        .tagged("connection.chooseadb", "Choose ADB executable")
                    Button("Retry") { engine.start() }
                        .buttonStyle(.borderedProminent)
                        .tagged("connection.retry", "Retry connection")
                }
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if engine.isPreparing && engine.devices.isEmpty {
            VStack(spacing: 12) {
                Spacer()
                ProgressView().controlSize(.large)
                Text("Checking Android Debug Bridge…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if engine.devices.isEmpty {
            VStack(spacing: 14) {
                Spacer()
                Image(systemName: "iphone.radiowaves.left.and.right")
                    .font(.system(size: 44))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(engine.isRefreshing ? "Scanning local network…" : "No wireless devices found")
                    .font(.headline)
                    .tagged("connection.empty", "Empty device state")
                Button {
                    openQRPairing()
                } label: {
                    Label("Pair with QR", systemImage: "qrcode")
                }
                .buttonStyle(.borderedProminent)
                .tagged("connection.empty.pairqr", "Pair with QR from empty state")
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if !engine.connectedDevices.isEmpty {
                        deviceSection(
                            title: "CONNECTED",
                            sectionKey: "connected",
                            devices: engine.connectedDevices
                        )
                    }
                    if !engine.availableDevices.isEmpty {
                        deviceSection(
                            title: "AVAILABLE",
                            sectionKey: "available",
                            devices: engine.availableDevices
                        )
                    }
                }
                .padding(20)
            }
            .feedbackViewport()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func deviceSection(title: String, sectionKey: String, devices: [PairingEngine.DiscoveredDevice]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.leading, 4)
                .tagged("connection.section.\(sectionKey)", "Device section heading")

            VStack(spacing: 0) {
                ForEach(Array(devices.enumerated()), id: \.element.id) { index, device in
                    if index > 0 {
                        Divider().padding(.leading, 48)
                    }
                    DeviceRowView(
                        device: device,
                        sectionKey: sectionKey,
                        index: index,
                        onConnect: { engine.connect(deviceID: device.id) },
                        onDisconnect: { engine.disconnect(deviceID: device.id) },
                        onToggleAutoConnect: { engine.toggleAutoConnect(deviceID: device.id) },
                        onAllowControls: { engine.allowPhoneControls(deviceID: device.id) }
                    )
                }
            }
            .background(Color(nsColor: .controlBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            )
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Button("Details") { showingDetails = true }
                .tagged("connection.details", "Show connection details")
            Spacer()
            if engine.adbError == nil {
                Button {
                    openQRPairing()
                } label: {
                    Label("Pair with QR", systemImage: "qrcode")
                }
                .disabled(engine.isPreparing)
                .tagged("connection.pairqr", "Open QR pairing sheet")
            }
            Button("Done") {
                engine.stop()
                NSApplication.shared.terminate(nil)
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .tagged("connection.done", "Close application")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private func openQRPairing() {
        showingQR = true
        engine.startQRPairing()
    }

    private func chooseADB() {
        let panel = NSOpenPanel()
        panel.title = "Choose the adb executable in Android SDK platform-tools"
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            engine.start(adbURL: url)
        }
    }
}

private struct DeviceRowView: View {
    let device: PairingEngine.DiscoveredDevice
    let sectionKey: String
    let index: Int
    let onConnect: () -> Void
    let onDisconnect: () -> Void
    let onToggleAutoConnect: () -> Void
    let onAllowControls: () -> Void

    private var tagPrefix: String { "connection.row.\(sectionKey).\(index)" }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                HStack(spacing: 6) {
                    if device.isConnected {
                        Circle()
                            .fill(Color.green)
                            .frame(width: 8, height: 8)
                            .accessibilityHidden(true)
                    }
                    Image(systemName: device.transport == .usb ? "cable.connector" : "iphone.gen3")
                        .font(.system(size: 20, weight: .regular))
                        .foregroundStyle(device.isConnected ? Color.primary : Color.secondary)
                        .frame(width: 20)
                        .accessibilityHidden(true)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(device.displayName)
                        .font(.body.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .tagged("\(tagPrefix).name", "Device name")
                    Text(device.metadataLine)
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .tagged("\(tagPrefix).meta", "Device metadata")
                    if let error = device.errorMessage {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .lineLimit(2)
                            .tagged("\(tagPrefix).error", "Device error")
                    }
                }

                Spacer(minLength: 8)

                if device.canToggleAutoConnect {
                    Button(action: onToggleAutoConnect) {
                        Image(systemName: device.autoConnect ? "star.fill" : "star")
                            .font(.system(size: 13))
                            .foregroundStyle(device.autoConnect ? Color.accentColor : Color.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(device.autoConnect ? "Disable auto-connect" : "Auto-connect on launch")
                    .tagged("\(tagPrefix).autoconnect", "Auto-connect toggle")
                }

                actionControl
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            if showsCompanionRow {
                Divider().padding(.horizontal, 14)
                companionSubrow
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
            }
        }
        .tagged(tagPrefix, "Device row")
    }

    private var showsCompanionRow: Bool {
        guard device.state == .connected else { return false }
        switch device.companion {
        case .needsGrant, .failed, .granting, .granted:
            return true
        case .notInstalled, .unknown:
            return false
        }
    }

    @ViewBuilder
    private var actionControl: some View {
        if device.isBusy {
            ProgressView()
                .controlSize(.small)
                .frame(minWidth: 76)
        } else if device.canDisconnect {
            Button("Disconnect", action: onDisconnect)
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .tagged("\(tagPrefix).disconnect", "Disconnect device")
        } else if device.isConnected {
            Text("Connected")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
        } else if device.transport != .usb {
            if device.isKnown {
                Button("Connect", action: onConnect)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                    .tagged("\(tagPrefix).connect", "Connect device")
            } else {
                Button("Connect", action: onConnect)
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .tagged("\(tagPrefix).connect", "Connect device")
            }
        }
    }

    @ViewBuilder
    private var companionSubrow: some View {
        switch device.companion {
        case .needsGrant, .failed:
            Button(action: onAllowControls) {
                Label(
                    device.companion == .failed ? "Retry Allow Phone Controls" : "Allow Phone Controls",
                    systemImage: "checkmark.seal"
                )
            }
            .buttonStyle(.bordered)
            .tint(.accentColor)
            .controlSize(.small)
            .tagged("connection.allowcontrols.\(index)", "Allow phone controls")
        case .granting:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Granting…").font(.caption).foregroundStyle(.secondary)
            }
        case .granted:
            Label("Phone controls allowed", systemImage: "checkmark.seal.fill")
                .font(.caption.weight(.medium))
                .foregroundStyle(.green)
                .tagged("connection.controlsallowed.\(index)", "Phone controls allowed")
        case .notInstalled, .unknown:
            EmptyView()
        }
    }
}

private struct QRPairingSheet: View {
    @ObservedObject var engine: PairingEngine
    @Binding var isPresented: Bool

    var body: some View {
        VStack(spacing: 16) {
            Text("Pair with QR")
                .font(.title2.bold())
                .tagged("connection.qr.title", "QR sheet title")

            Group {
                if let payload = engine.qrPayload, engine.pairingPhase == .scanning, let qr = qrImage(payload) {
                    Image(nsImage: qr)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .padding(14)
                        .background(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(Color.black.opacity(0.08), lineWidth: 1)
                        )
                        .frame(width: 220, height: 220)
                        .accessibilityLabel("Android wireless debugging pairing QR code")
                        .tagged("connection.qr", "Pairing QR code")
                } else if engine.pairingPhase == .failed {
                    VStack(spacing: 12) {
                        Image(systemName: "wifi.exclamationmark")
                            .font(.system(size: 48))
                            .foregroundStyle(.orange)
                        Text(engine.pairingStatus)
                            .font(.callout)
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 12)
                    }
                    .frame(height: 220)
                } else {
                    ProgressView()
                        .controlSize(.large)
                        .frame(height: 220)
                }
            }

            if engine.pairingPhase != .failed {
                VStack(spacing: 6) {
                    Text("Wireless debugging → Pair device with QR code")
                        .font(.callout)
                        .multilineTextAlignment(.center)
                        .tagged("connection.instructions", "Scan instructions")
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text(engine.pairingStatus.isEmpty ? "Waiting for scan…" : engine.pairingStatus)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Divider()

            HStack {
                Spacer()
                if engine.pairingPhase == .failed {
                    Button("Retry") { engine.startQRPairing() }
                        .buttonStyle(.borderedProminent)
                        .tagged("connection.qr.retry", "Retry QR pairing")
                }
                Button("Cancel") {
                    engine.cancelQRPairing()
                    isPresented = false
                }
                .keyboardShortcut(.cancelAction)
                .tagged("connection.qr.cancel", "Cancel QR pairing")
            }
        }
        .padding(22)
        .frame(width: 360)
    }

    private func qrImage(_ payload: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(payload.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
              let cg = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }
}

private struct DetailsSheet: View {
    let log: String
    let onChooseADB: () -> Void
    @Binding var isPresented: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Connection details").font(.title2.bold())
            ScrollView {
                Text(log.isEmpty ? "No diagnostic log entries yet." : log)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Button("Choose ADB…", action: onChooseADB)
                    .tagged("connection.details.chooseadb", "Choose ADB from details")
                Spacer()
                Button("Close") { isPresented = false }
                    .keyboardShortcut(.cancelAction)
                    .tagged("connection.details.close", "Close details sheet")
            }
        }
        .padding(24)
        .frame(width: 540, height: 360)
    }
}

extension View {
    @ViewBuilder func tagged(_ id: @autoclosure () -> String, _ label: @autoclosure () -> String) -> some View {
        #if DEBUG
        self.feedbackTarget(id(), label: label())
        #else
        self
        #endif
    }
}
