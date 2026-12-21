import Foundation
import Combine
import Security
import Darwin

@MainActor
final class PairingEngine: NSObject, ObservableObject {
    enum TransportKind: String, Codable, Equatable {
        case wifi
        case tailscale
        case usb

        var label: String {
            switch self {
            case .wifi: return "Wi-Fi"
            case .tailscale: return "Tailscale"
            case .usb: return "USB"
            }
        }
    }

    enum DeviceConnectionState: Equatable {
        case connected
        case connecting
        case disconnecting
        case available
        case unauthorized
        case offline
    }

    enum Companion: Equatable {
        case unknown
        case notInstalled
        case needsGrant
        case granting
        case granted
        case failed
    }

    enum PairingPhase: Equatable {
        case idle
        case scanning
        case pairing
        case connecting
        case succeeded
        case failed
    }

    struct KnownDevice: Codable, Equatable {
        var id: String
        var displayName: String
        var model: String?
        var hardwareSerial: String?
        var mdnsServiceName: String?
        var tailnetIP: String?
        var tailnetName: String?
        var lastEndpoint: String?
        var autoConnect: Bool
        var lastConnectedAt: Date?
    }

    struct DiscoveredDevice: Identifiable, Equatable {
        let id: String
        var displayName: String
        var model: String?
        var transport: TransportKind
        var state: DeviceConnectionState
        var adbSerial: String?
        var transportID: String?
        var wirelessSerials: [String]
        var wirelessTransportIDs: [String: String?]
        var endpoint: String?
        var mdnsServiceName: String?
        var tailnetIP: String?
        var tailnetName: String?
        var hardwareSerial: String?
        var isKnown: Bool
        var autoConnect: Bool
        var companion: Companion
        var errorMessage: String?

        var isConnected: Bool { state == .connected || state == .disconnecting }
        var isBusy: Bool { state == .connecting || state == .disconnecting }
        var canDisconnect: Bool { isConnected && !wirelessSerials.isEmpty }
        var hasStableIdentity: Bool { hardwareSerial != nil || mdnsServiceName != nil || tailnetIP != nil }
        var canToggleAutoConnect: Bool { (transport != .usb || !wirelessSerials.isEmpty) && hasStableIdentity }

        var metadataLine: String {
            var parts: [String] = []
            if let model, !model.isEmpty, model.caseInsensitiveCompare(displayName) != .orderedSame {
                parts.append(model)
            }
            parts.append(transport.label)
            if let endpoint, !endpoint.isEmpty {
                parts.append(endpoint)
            } else if let tailnetIP, !tailnetIP.isEmpty {
                parts.append(tailnetIP)
            } else if let adbSerial, !adbSerial.isEmpty, transport == .usb {
                parts.append(adbSerial)
            }
            if state == .unauthorized {
                parts.append("Unauthorized")
            } else if state == .offline {
                parts.append("Offline")
            }
            return parts.joined(separator: " · ")
        }
    }

    struct VerifiedIdentity: Equatable {
        let displayName: String
        let model: String
        let hardwareSerial: String?
    }

    private struct VerifiedEntry: Equatable {
        let identity: VerifiedIdentity
        let transportID: String?
    }

    struct DeviceRow: Equatable {
        let serial: String
        let state: String
        let model: String?
        let product: String?
        let device: String?
        let transportID: String?
        let isUSB: Bool
    }

    struct Service: Equatable {
        let name: String
        let type: String
        let endpoint: String
        let host: String
    }

    struct TailnetPhone: Equatable {
        let name: String
        let address: String
    }

    static let companionPackage = "com.monroestone.connectandroid"
    static let knownDevicesKey = "knownAndroidDevices.v1"
    nonisolated static let selectedADBPathKey = "selectedADBPath"
    /// adbd binds wireless debugging to an ephemeral port (Linux 32768–60999).
    static let adbPortRange: ClosedRange<UInt16> = 32768...60999

    @Published private(set) var devices: [DiscoveredDevice] = []
    @Published private(set) var isPreparing = false
    @Published private(set) var isRefreshing = false
    @Published private(set) var refreshCount = 0
    @Published private(set) var adbError: String?
    @Published private(set) var adbPath = ""
    @Published private(set) var log = ""

    @Published private(set) var pairingPhase: PairingPhase = .idle
    @Published private(set) var pairingStatus = ""
    @Published private(set) var qrPayload: String?

    var connectedDevices: [DiscoveredDevice] { devices.filter(\.isConnected) }
    var availableDevices: [DiscoveredDevice] { devices.filter { !$0.isConnected } }

    var summaryText: String {
        if let adbError { return adbError }
        if isPreparing && devices.isEmpty { return "Checking Android Debug Bridge…" }
        let connected = connectedDevices.count
        let available = availableDevices.count
        if connected == 0 && available == 0 {
            return isRefreshing ? "Scanning local network…" : "No devices found"
        }
        var parts: [String] = []
        if connected > 0 { parts.append("\(connected) connected") }
        if available > 0 { parts.append("\(available) available") }
        return parts.joined(separator: " · ")
    }

    /// Tests turn this off so they never probe the real tailnet.
    var tailnetEnabled = true
    /// Tests can disable periodic polling to keep subprocess logs deterministic.
    var pollingEnabled = true
    /// Tests can disable Bonjour discovery so only mocked `adb mdns services` are seen.
    var bonjourEnabled = true
    /// Bounded window after initial preparation during which snapshotted launch stars may auto-connect once.
    var launchAutoConnectWindow: TimeInterval = 4.0

    private let defaults: UserDefaults
    private let resultURL: URL?
    private var resultFinished = false
    private var generation = UUID()
    private var startTask: Task<Void, Never>?
    private var pollTask: Task<Void, Never>?
    private var pairingTask: Task<Void, Never>?
    private var deviceTasks: [String: Task<Void, Never>] = [:]
    private var companionTasks: [String: Task<Void, Never>] = [:]
    private var discovery: BonjourDiscovery?

    private var knownDevices: [KnownDevice] = []
    private var latestRows: [DeviceRow] = []
    private var adbMdnsServices: [Service] = []
    private var latestServices: [Service] = []
    private var tailnetPeers: [TailnetPhone] = []
    private var verifiedEntries: [String: VerifiedEntry] = [:]
    private var busyStates: [String: DeviceConnectionState] = [:]
    private var companionStates: [String: Companion] = [:]
    private var companionEpochs: [String: Int] = [:]
    private var grantingPhysicalKeys: Set<String> = []
    private var rowErrors: [String: String] = [:]
    private var loggedUnusableStates: [String: String] = [:]
    private var pendingLaunchAutoConnectIDs: Set<String> = []
    private var launchAutoConnectDeadline: Date = .distantPast
    private var initialInventoryCompleted = false
    private var refreshInFlight = false
    private var pendingRefreshIncludeTailscale: Bool?
    private var refreshWaiters: [CheckedContinuation<Void, Never>] = []

    init(defaults: UserDefaults = .standard, resultURL: URL? = nil) {
        self.defaults = defaults
        self.resultURL = resultURL
        super.init()
        self.knownDevices = Self.loadKnownDevices(from: defaults)
    }

    func start(adbURL: URL? = nil) {
        stop(emitCancelled: false)
        let run = UUID()
        generation = run
        resultFinished = false
        log = ""
        adbError = nil
        isPreparing = true
        isRefreshing = false
        refreshCount = 0
        devices = []
        latestRows = []
        adbMdnsServices = []
        latestServices = []
        tailnetPeers = []
        verifiedEntries = [:]
        busyStates = [:]
        companionStates = [:]
        companionEpochs = [:]
        grantingPhysicalKeys = []
        rowErrors = [:]
        loggedUnusableStates = [:]
        knownDevices = Self.loadKnownDevices(from: defaults)
        pendingLaunchAutoConnectIDs = Set(knownDevices.filter(\.autoConnect).map(\.id))
        launchAutoConnectDeadline = .distantPast
        initialInventoryCompleted = false
        refreshInFlight = false
        pendingRefreshIncludeTailscale = nil
        resumeRefreshWaiters()

        startTask = Task { [weak self] in
            guard let self else { return }
            do {
                try Task.checkCancellation()
                try self.writeResult("pending")
                try await self.prepareAndDiscover(adbURL: adbURL, run: run)
            } catch is CancellationError {
                // Cancelled by stop() or restart.
            } catch {
                if self.generation == run {
                    self.adbError = error.localizedDescription
                    self.isPreparing = false
                    self.isRefreshing = false
                    self.record("Stopped: \(error.localizedDescription)")
                    self.recordTerminalResult("failed", message: error.localizedDescription)
                }
            }
        }
    }

    func stop() {
        stop(emitCancelled: true)
    }

    private func stop(emitCancelled: Bool) {
        if emitCancelled, resultURL != nil, !resultFinished {
            recordTerminalResult("cancelled")
        }
        generation = UUID()
        startTask?.cancel(); startTask = nil
        pollTask?.cancel(); pollTask = nil
        pairingTask?.cancel(); pairingTask = nil
        deviceTasks.values.forEach { $0.cancel() }; deviceTasks.removeAll()
        companionTasks.values.forEach { $0.cancel() }; companionTasks.removeAll()
        discovery?.stop(); discovery = nil
        qrPayload = nil
        pairingPhase = .idle
        pairingStatus = ""
        isPreparing = false
        isRefreshing = false
        grantingPhysicalKeys = []
        pendingLaunchAutoConnectIDs = []
        launchAutoConnectDeadline = .distantPast
        initialInventoryCompleted = false
        refreshInFlight = false
        pendingRefreshIncludeTailscale = nil
        resumeRefreshWaiters()
    }

    private func resumeRefreshWaiters() {
        let waiters = refreshWaiters
        refreshWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    func refresh() {
        guard !adbPath.isEmpty, adbError == nil else {
            start()
            return
        }
        // Invalidate all completed companion states on explicit user refresh so installations and revocations reflect immediately.
        for id in Array(companionStates.keys) where companionTasks[id] == nil {
            companionStates.removeValue(forKey: id)
            if let key = companionPhysicalKey(forDeviceID: id) {
                companionEpochs[key, default: 0] += 1
            }
        }
        let run = generation
        Task { [weak self] in
            guard let self, self.generation == run else { return }
            await self.refreshInventory(includeTailscale: true, run: run)
        }
    }

    func connect(deviceID: String) {
        guard let device = devices.first(where: { $0.id == deviceID }),
              !device.isConnected,
              !device.isBusy,
              device.transport != .usb,
              !adbPath.isEmpty else { return }

        let run = generation
        rowErrors.removeValue(forKey: deviceID)
        busyStates[deviceID] = .connecting
        rebuildDevices()

        deviceTasks[deviceID]?.cancel()
        deviceTasks[deviceID] = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.generation == run {
                    self.busyStates.removeValue(forKey: deviceID)
                    self.deviceTasks.removeValue(forKey: deviceID)
                    self.rebuildDevices()
                }
            }
            do {
                try await self.performConnect(device: device, run: run)
            } catch is CancellationError {
                return
            } catch {
                if self.generation == run {
                    self.rowErrors[deviceID] = error.localizedDescription
                    self.record("Connect failed for \(device.displayName): \(error.localizedDescription)")
                }
            }
        }
    }

    func disconnect(deviceID: String) {
        guard let device = devices.first(where: { $0.id == deviceID }),
              device.canDisconnect,
              !adbPath.isEmpty else { return }

        let run = generation
        pendingLaunchAutoConnectIDs.remove(deviceID)
        rowErrors.removeValue(forKey: deviceID)
        busyStates[deviceID] = .disconnecting
        rebuildDevices()

        deviceTasks[deviceID]?.cancel()
        deviceTasks[deviceID] = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.generation == run {
                    self.busyStates.removeValue(forKey: deviceID)
                    self.deviceTasks.removeValue(forKey: deviceID)
                    self.rebuildDevices()
                }
            }
            do {
                try await self.performDisconnect(device: device, serials: device.wirelessSerials, run: run)
            } catch is CancellationError {
                return
            } catch {
                if self.generation == run {
                    self.rowErrors[deviceID] = error.localizedDescription
                    self.record("Disconnect failed for \(device.displayName): \(error.localizedDescription)")
                }
            }
        }
    }

    func toggleAutoConnect(deviceID: String) {
        guard let device = devices.first(where: { $0.id == deviceID }),
              device.canToggleAutoConnect else { return }
        let newValue = !device.autoConnect
        if !newValue {
            pendingLaunchAutoConnectIDs.remove(deviceID)
        }
        upsertKnownDevice(
            id: device.id,
            displayName: device.displayName,
            model: device.model,
            hardwareSerial: device.hardwareSerial,
            mdnsServiceName: device.mdnsServiceName,
            tailnetIP: device.tailnetIP,
            tailnetName: device.tailnetName,
            lastEndpoint: device.endpoint,
            autoConnectOverride: newValue,
            connectedNow: false
        )
        record("\(newValue ? "Enabled" : "Disabled") auto-connect for \(device.displayName).")
        rebuildDevices()
    }

    func allowPhoneControls(deviceID: String) {
        guard let device = devices.first(where: { $0.id == deviceID }),
              device.state == .connected,
              let serial = device.adbSerial,
              device.companion == .needsGrant || device.companion == .failed else { return }

        // Confirm the selected row still matches its verified transport and expected hardware serial before granting privileges.
        guard let verified = verifiedEntries[serial],
              verified.transportID == device.transportID,
              (device.hardwareSerial == nil || verified.identity.hardwareSerial == device.hardwareSerial) else {
            rowErrors[deviceID] = "Device transport changed. Refresh and retry."
            rebuildDevices()
            return
        }

        let run = generation
        let physicalKey = device.hardwareSerial ?? device.id
        grantingPhysicalKeys.insert(physicalKey)
        let grantEpoch = (companionEpochs[physicalKey] ?? 0) + 1
        companionEpochs[physicalKey] = grantEpoch
        // Cancel any in-flight companion checks for this physical phone so an older read cannot overwrite this grant.
        for other in devices where (other.hardwareSerial ?? other.id) == physicalKey {
            companionTasks[other.id]?.cancel()
            companionTasks.removeValue(forKey: other.id)
        }
        companionStates[deviceID] = .granting
        rebuildDevices()

        let transportID = verified.transportID
        let target = Self.targetArgs(serial: serial, transportID: transportID)
        companionTasks[deviceID] = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.generation == run {
                    self.grantingPhysicalKeys.remove(physicalKey)
                    self.companionTasks.removeValue(forKey: deviceID)
                }
            }
            do {
                _ = try await self.adb(target + ["shell", "pm", "grant", Self.companionPackage,
                                        "android.permission.WRITE_SECURE_SETTINGS"], timeout: 10)
                guard self.generation == run, self.companionEpochs[physicalKey] == grantEpoch else { return }
                self.record("Granted phone controls for \(device.displayName).")
                // Invalidate any concurrent peer reads and bump epoch before re-verifying grant state.
                let verifyEpoch = grantEpoch + 1
                self.companionEpochs[physicalKey] = verifyEpoch
                for other in self.devices where other.id != deviceID && (other.hardwareSerial ?? other.id) == physicalKey {
                    self.companionTasks[other.id]?.cancel()
                    self.companionTasks.removeValue(forKey: other.id)
                }
                await self.checkCompanion(deviceID: deviceID, serial: serial, transportID: transportID, physicalKey: physicalKey, epoch: verifyEpoch, run: run)
            } catch is CancellationError {
                return
            } catch {
                guard self.generation == run, self.companionEpochs[physicalKey] == grantEpoch else { return }
                self.companionStates[deviceID] = .failed
                self.record("Could not grant phone controls for \(device.displayName): \(error.localizedDescription)")
                self.rebuildDevices()
            }
        }
    }

    // MARK: QR Pairing (independent of existing connections)

    func startQRPairing() {
        guard !adbPath.isEmpty, adbError == nil else { return }
        cancelQRPairing()
        let run = generation
        ensureDiscoveryStarted()

        pairingTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.runQRPairing(run: run)
            } catch is CancellationError {
                return
            } catch {
                if self.generation == run {
                    self.qrPayload = nil
                    self.pairingPhase = .failed
                    self.pairingStatus = error.localizedDescription
                    self.record("QR pairing failed: \(error.localizedDescription)")
                    self.recordTerminalResult("failed", message: error.localizedDescription)
                }
            }
        }
    }

    func cancelQRPairing() {
        pairingTask?.cancel()
        pairingTask = nil
        qrPayload = nil
        pairingPhase = .idle
        pairingStatus = ""
    }

    // MARK: Internals

    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private struct AutomationResult: Encodable {
        let version = 1
        let state: String
        let device: String?
        let serial: String?
        let message: String?
    }

    private func writeResult(_ state: String, device: String? = nil,
                             serial: String? = nil, message: String? = nil) throws {
        guard let resultURL, !resultFinished else { return }
        let files = FileManager.default
        let staging = resultURL.deletingLastPathComponent()
            .appendingPathComponent(".connect-android-" + UUID().uuidString, isDirectory: true)
        do {
            try files.createDirectory(at: staging, withIntermediateDirectories: false,
                                      attributes: [.posixPermissions: 0o700])
            defer { try? files.removeItem(at: staging) }
            let temporary = staging.appendingPathComponent("result.json")
            let data = try JSONEncoder().encode(AutomationResult(state: state, device: device,
                                                                 serial: serial, message: message))
            guard files.createFile(atPath: temporary.path, contents: data,
                                   attributes: [.posixPermissions: 0o600]),
                  Darwin.rename(temporary.path, resultURL.path) == 0 else {
                throw CocoaError(.fileWriteUnknown)
            }
            if state != "pending" {
                resultFinished = true
            }
        } catch {
            throw Failure(message: "Could not write the automation result. Use a writable result path.")
        }
    }

    private func recordTerminalResult(_ state: String, device: String? = nil,
                                      serial: String? = nil, message: String? = nil) {
        guard resultURL != nil, !resultFinished else { return }
        do { try writeResult(state, device: device, serial: serial, message: message) }
        catch { record(error.localizedDescription) }
    }

    private func record(_ message: String) {
        log += "\(Date().formatted(date: .omitted, time: .standard))  \(message)\n"
        if log.count > 32_000 { log = String(log.suffix(24_000)) }
    }

    private func ensureDiscoveryStarted() {
        guard bonjourEnabled, discovery == nil else { return }
        let browser = BonjourDiscovery()
        let run = generation
        browser.onChange = { [weak self] in
            guard let self, self.generation == run else { return }
            self.latestServices = Self.mergeServices(bonjour: browser.services, adb: self.adbMdnsServices)
            self.rebuildDevices()
            self.triggerPendingLaunchAutoConnects(run: run)
        }
        discovery = browser
        browser.start()
    }

    private func prepareAndDiscover(adbURL: URL?, run: UUID) async throws {
        if let adbURL { defaults.set(adbURL.path, forKey: Self.selectedADBPathKey) }
        guard let path = Self.resolveADB(explicit: adbURL?.path, defaults: defaults) else {
            throw Failure(message: "ADB was not found. Install Android SDK Platform-Tools, then choose its adb executable.")
        }
        adbPath = path
        record("Using \(path)")

        // A failed inventory is not evidence that no transports exist: never kill blindly.
        let inventory = try await adb(["devices", "-l"])
        try Task.checkCancellation()
        guard generation == run else { return }

        let initialRows = Self.deviceRows(inventory)
        let confirmedRows = initialRows.isEmpty ? Self.deviceRows(try await adb(["devices", "-l"])) : initialRows
        try Task.checkCancellation()
        guard generation == run else { return }

        if confirmedRows.isEmpty {
            record("No existing transports; refreshing the ADB server once.")
            _ = try await adb(["kill-server"])
            _ = try await adb(["start-server"])
        } else {
            record("Preserving \(confirmedRows.count) existing ADB transport(s).")
        }

        ensureDiscoveryStarted()
        isPreparing = false

        await refreshInventory(includeTailscale: true, run: run)
        try Task.checkCancellation()
        guard generation == run else { return }

        // Start the bounded launch auto-connect window after the initial reconciliation completes,
        // guaranteeing at least one full discovery pass before pending launch stars expire.
        initialInventoryCompleted = true
        launchAutoConnectDeadline = Date().addingTimeInterval(launchAutoConnectWindow)
        triggerPendingLaunchAutoConnects(run: run)

        if pollingEnabled {
            pollTask?.cancel()
            pollTask = Task { [weak self] in
                guard let self else { return }
                var tick = 0
                while !Task.isCancelled && self.generation == run {
                    try? await Task.sleep(nanoseconds: 2_500_000_000)
                    if Task.isCancelled || self.generation != run { break }
                    tick += 1
                    await self.refreshInventory(includeTailscale: tick % 4 == 0, run: run)
                }
            }
        }
    }

    private func refreshInventory(includeTailscale: Bool, run: UUID) async {
        guard generation == run, !adbPath.isEmpty else { return }
        // Serialize / coalesce overlapping inventory passes and await completion of the queued pass.
        if refreshInFlight {
            pendingRefreshIncludeTailscale = (pendingRefreshIncludeTailscale ?? false) || includeTailscale
            await withCheckedContinuation { continuation in
                refreshWaiters.append(continuation)
            }
            return
        }
        refreshInFlight = true
        isRefreshing = true
        defer {
            if generation == run {
                refreshInFlight = false
                isRefreshing = false
                resumeRefreshWaiters()
            }
        }

        var nextIncludeTailscale: Bool? = includeTailscale
        while let shouldIncludeTailscale = nextIncludeTailscale, generation == run, !Task.isCancelled {
            nextIncludeTailscale = nil
            await runSingleInventoryPass(includeTailscale: shouldIncludeTailscale, run: run)
            guard generation == run, !Task.isCancelled else { break }
            if let queued = pendingRefreshIncludeTailscale {
                pendingRefreshIncludeTailscale = nil
                nextIncludeTailscale = queued
            }
        }
    }

    private func runSingleInventoryPass(includeTailscale: Bool, run: UUID) async {
        // Discover eligible Tailscale peers BEFORE persisting verified ADB transports so existing
        // Tailscale-starred peers merge cleanly on initial reconciliation.
        if includeTailscale {
            await refreshTailscalePeers(run: run)
            guard generation == run else { return }
        }

        let adbServices = (try? Self.parseServices(await adb(["mdns", "services"], timeout: 3))) ?? []
        guard generation == run else { return }
        adbMdnsServices = adbServices
        latestServices = Self.mergeServices(bonjour: discovery?.services ?? [], adb: adbMdnsServices)

        if let rawDevices = try? await adb(["devices", "-l"], timeout: 10) {
            guard generation == run else { return }
            let rows = Self.deviceRows(rawDevices)
            latestRows = rows
            let activeRowsBySerial = Dictionary(
                rows.filter { $0.state == "device" }.map { ($0.serial, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            // Invalidate cached verification and companion state whenever a serial disappears or its transport_id changes.
            for serial in Array(verifiedEntries.keys) {
                guard let currentRow = activeRowsBySerial[serial] else {
                    verifiedEntries.removeValue(forKey: serial)
                    continue
                }
                if verifiedEntries[serial]?.transportID != currentRow.transportID {
                    verifiedEntries.removeValue(forKey: serial)
                    for existing in devices where existing.adbSerial == serial || existing.wirelessSerials.contains(serial) {
                        companionStates.removeValue(forKey: existing.id)
                    }
                }
            }

            var activeUnusable: [String: String] = [:]
            for row in rows where row.state != "device" {
                activeUnusable[row.serial] = row.state
                if loggedUnusableStates[row.serial] != row.state {
                    record("\(row.serial) is listed but not usable: \(Self.unusableReason(state: row.state))")
                }
            }
            for row in rows where row.state == "device" && !Self.isEmulatorSerial(row.serial) {
                if verifiedEntries[row.serial] == nil {
                    if let identity = try? await verify(row.serial, transportID: row.transportID) {
                        guard generation == run else { return }
                        // Ensure this row wasn't replaced while verify was running.
                        guard latestRows.contains(where: { $0.serial == row.serial && $0.transportID == row.transportID && $0.state == "device" }) else {
                            continue
                        }
                        verifiedEntries[row.serial] = VerifiedEntry(identity: identity, transportID: row.transportID)
                        recordKnownFromConnectedRow(row, identity: identity)
                    } else {
                        guard generation == run else { return }
                        activeUnusable[row.serial] = "unanswered"
                        if loggedUnusableStates[row.serial] != "unanswered" {
                            record("\(row.serial) is listed but not usable: \(Self.unansweredReason)")
                        }
                    }
                }
            }
            if resultURL != nil, !resultFinished {
                if let ready = verifiedEntries.sorted(by: { $0.key < $1.key }).first {
                    recordTerminalResult("ready", device: ready.value.identity.model, serial: ready.key)
                } else {
                    for row in rows where row.state == "device" && Self.isEmulatorSerial(row.serial) {
                        if let identity = try? await verify(row.serial, transportID: row.transportID) {
                            guard generation == run else { return }
                            recordTerminalResult("ready", device: identity.model, serial: row.serial)
                            break
                        } else {
                            guard generation == run else { return }
                            activeUnusable[row.serial] = "unanswered"
                            if loggedUnusableStates[row.serial] != "unanswered" {
                                record("\(row.serial) is listed but not usable: \(Self.unansweredReason)")
                            }
                        }
                    }
                }
            }
            loggedUnusableStates = activeUnusable
        }

        rebuildDevices()
        scheduleCompanionChecks(run: run)
        triggerPendingLaunchAutoConnects(run: run)
        refreshCount += 1
    }

    private func refreshTailscalePeers(run: UUID) async {
        guard generation == run else { return }
        if tailnetEnabled, let tailscale = Self.tailscaleExecutable() {
            let json = (try? await adb(["status", "--json"], timeout: 6, executable: tailscale)) ?? ""
            guard generation == run else { return }
            tailnetPeers = Self.ownAndroidPeers(fromTailscaleStatus: Data(json.utf8))
            if !tailnetPeers.isEmpty {
                record("Found \(tailnetPeers.count) own online Android tailnet peer(s).")
            }
        } else {
            tailnetPeers = []
        }
    }

    private func triggerPendingLaunchAutoConnects(run: UUID) {
        guard generation == run, initialInventoryCompleted, !pendingLaunchAutoConnectIDs.isEmpty else { return }
        if Date() > launchAutoConnectDeadline {
            pendingLaunchAutoConnectIDs.removeAll()
            return
        }
        for device in devices where pendingLaunchAutoConnectIDs.contains(device.id) {
            if device.isConnected {
                pendingLaunchAutoConnectIDs.remove(device.id)
            } else if device.state == .available && !device.isBusy && device.autoConnect {
                pendingLaunchAutoConnectIDs.remove(device.id)
                record("Auto-connecting starred device \(device.displayName).")
                connect(deviceID: device.id)
            }
        }
    }

    private func performConnect(device: DiscoveredDevice, run: UUID) async throws {
        var tried = Set<String>()
        func attempt(_ endpoint: String, reason: String) async throws -> (VerifiedIdentity, String?)? {
            guard tried.insert(endpoint).inserted else { return nil }
            try Task.checkCancellation()
            // Require positive evidence that this attempt created the transport before any mismatch cleanup.
            let preRows = try? Self.deviceRows(await adb(["devices", "-l"], timeout: 5))
            record("Connecting to \(device.displayName) via \(reason) (\(endpoint)).")
            let connectOut = (try? await adb(["connect", endpoint], timeout: 10)) ?? ""
            let postRows = (try? Self.deviceRows(await adb(["devices", "-l"], timeout: 5))) ?? []
            let matchedRow = postRows.first { $0.serial == endpoint && $0.state == "device" }
            let observedTransportID = matchedRow?.transportID
            if let identity = try? await verify(endpoint, transportID: observedTransportID) {
                try Task.checkCancellation()
                if let expectedSerial = device.hardwareSerial,
                   identity.hardwareSerial != expectedSerial {
                    record("Rejected \(endpoint): hardware serial mismatch for \(device.displayName).")
                    let definitelyCreatedByUs = preRows != nil
                        && !(preRows!.contains { $0.serial == endpoint })
                        && !connectOut.lowercased().contains("already connected")
                    if definitelyCreatedByUs {
                        _ = try? await adb(["disconnect", endpoint], timeout: 5)
                    }
                    return nil
                }
                return (identity, observedTransportID)
            }
            return nil
        }

        var connectedEndpoint: String?
        var verified: VerifiedIdentity?
        var verifiedTID: String?

        // Route Wi-Fi rows through LAN first; Tailscale rows must revalidate Tailscale eligibility before any attempt.
        if device.transport == .wifi, let endpoint = device.endpoint {
            if let (id, tid) = try await attempt(endpoint, reason: "Wi-Fi") {
                connectedEndpoint = endpoint
                verified = id
                verifiedTID = tid
            } else if let mdnsName = device.mdnsServiceName {
                // Re-query mDNS once in case the phone rotated its ephemeral port.
                let fresh = try await services()
                if let updated = fresh.first(where: { $0.type == "_adb-tls-connect._tcp" && $0.name == mdnsName }),
                   let (id, tid) = try await attempt(updated.endpoint, reason: "refreshed Wi-Fi record") {
                    connectedEndpoint = updated.endpoint
                    verified = id
                    verifiedTID = tid
                }
            }
        }

        if verified == nil, tailnetEnabled, let tailnetIP = device.tailnetIP {
            // Revalidate Tailscale peer eligibility right before probing so offline/removed peers are never scanned.
            await refreshTailscalePeers(run: run)
            try Task.checkCancellation()
            guard generation == run else { return }
            if tailnetPeers.contains(where: { $0.address == tailnetIP }) {
                // Try active/remembered Tailscale endpoint first before scanning ports.
                let knownLast = knownDevices.first(where: { $0.id == device.id || $0.tailnetIP == tailnetIP })?.lastEndpoint
                let candidateTailscaleEndpoints = [device.endpoint, knownLast]
                    .compactMap { $0 }
                    .filter { $0.hasPrefix("\(tailnetIP):") }
                for candidate in candidateTailscaleEndpoints where verified == nil {
                    if let (id, tid) = try await attempt(candidate, reason: "Tailscale address") {
                        connectedEndpoint = candidate
                        verified = id
                        verifiedTID = tid
                    }
                }

                if verified == nil {
                    record("Scanning \(device.displayName) (\(tailnetIP)) for wireless debugging port.")
                    let ports = await Self.openPorts(host: tailnetIP, ports: Self.adbPortRange)
                    try Task.checkCancellation()
                    record("Found \(ports.count) open port(s) on \(device.displayName).")
                    for port in ports {
                        let candidate = "\(tailnetIP):\(port)"
                        if let (id, tid) = try await attempt(candidate, reason: "Tailscale") {
                            connectedEndpoint = candidate
                            verified = id
                            verifiedTID = tid
                            break
                        }
                    }
                }
            }
        }

        guard let endpoint = connectedEndpoint, let identity = verified else {
            throw Failure(message: "Could not verify wireless debugging. Check Wireless debugging on the phone.")
        }

        guard generation == run else { return }
        verifiedEntries[endpoint] = VerifiedEntry(identity: identity, transportID: verifiedTID)
        upsertKnownDevice(
            id: identity.hardwareSerial ?? device.hardwareSerial ?? device.id,
            displayName: identity.displayName,
            model: identity.model,
            hardwareSerial: identity.hardwareSerial ?? device.hardwareSerial,
            mdnsServiceName: device.mdnsServiceName,
            tailnetIP: device.tailnetIP,
            tailnetName: device.tailnetName,
            lastEndpoint: endpoint,
            autoConnectOverride: nil,
            connectedNow: true
        )
        record("Connected \(identity.displayName) (\(endpoint)).")
        recordTerminalResult("ready", device: identity.model, serial: endpoint)
        busyStates.removeValue(forKey: device.id)
        await refreshInventory(includeTailscale: false, run: run)
    }

    private func performDisconnect(device: DiscoveredDevice, serials: [String], run: UUID) async throws {
        // Confirm transport ownership against fresh inventory before disconnecting reusable serials.
        let freshRows = (try? Self.deviceRows(await adb(["devices", "-l"], timeout: 5))) ?? latestRows
        try Task.checkCancellation()
        var ownedSerials: [String] = []
        for serial in serials {
            if let expectedTID = device.wirelessTransportIDs[serial], let expected = expectedTID {
                if let currentRow = freshRows.first(where: { $0.serial == serial }) {
                    if currentRow.transportID == expected {
                        ownedSerials.append(serial)
                    } else {
                        record("Skipped disconnect for \(serial): transport_id changed (\(expected) -> \(currentRow.transportID ?? "nil")).")
                    }
                }
            } else {
                ownedSerials.append(serial)
            }
        }

        record("Disconnecting \(device.displayName) (\(ownedSerials.joined(separator: ", "))).")
        for serial in ownedSerials {
            _ = try? await adb(["disconnect", serial], timeout: 8)
            try Task.checkCancellation()
        }

        // If ADB attached an mDNS TLS serial and it's still listed, also try disconnecting by resolved ip:port.
        if ownedSerials.contains(where: { $0.contains("._adb-tls-connect._tcp") }),
           let endpoint = device.endpoint,
           !ownedSerials.contains(endpoint) {
            let check = (try? Self.deviceRows(await adb(["devices", "-l"], timeout: 5))) ?? []
            if check.contains(where: { ownedSerials.contains($0.serial) }) {
                _ = try? await adb(["disconnect", endpoint], timeout: 8)
            }
        }

        try Task.checkCancellation()
        guard generation == run else { return }
        for serial in ownedSerials {
            verifiedEntries.removeValue(forKey: serial)
        }
        companionStates.removeValue(forKey: device.id)
        companionTasks[device.id]?.cancel()
        companionTasks.removeValue(forKey: device.id)
        busyStates.removeValue(forKey: device.id)

        await refreshInventory(includeTailscale: false, run: run)
        guard generation == run else { return }
        let ownedSet = Set(ownedSerials)
        if latestRows.contains(where: { row in
            guard ownedSet.contains(row.serial), row.state == "device" else { return false }
            if let expectedTID = device.wirelessTransportIDs[row.serial], let expected = expectedTID {
                return row.transportID == expected
            }
            return true
        }) {
            throw Failure(message: "ADB kept this mDNS connection attached.")
        }
        record("Disconnected \(device.displayName).")
    }

    private func runQRPairing(run: UUID) async throws {
        let service = "studio-" + (try Self.randomHex(count: 8))
        let password = try Self.randomHex(count: 16)
        let beforeQR = Set(latestRows.filter { $0.state == "device" }.map(\.serial))
        qrPayload = "WIFI:T:ADB;S:\(service);P:\(password);;"
        pairingPhase = .scanning
        pairingStatus = "Waiting for scan…"
        record("QR ready. Waiting up to five minutes for the scanned phone.")

        let deadline = Date().addingTimeInterval(300)
        var pairing: Service?
        while Date() < deadline {
            try Task.checkCancellation()
            guard generation == run else { return }
            let found = try await services()
            pairing = found.first { $0.name == service && $0.type == "_adb-tls-pairing._tcp" }
            if pairing != nil { break }
            // ADB may auto-connect a previously paired phone while its Bonjour advertisement is still missing.
            if let raw = try? await adb(["devices", "-l"], timeout: 5) {
                guard generation == run else { return }
                let newlyConnected = Self.deviceRows(raw).filter {
                    $0.state == "device" && Self.isNetworkSerial($0.serial) && !beforeQR.contains($0.serial)
                }
                if newlyConnected.count == 1, let row = newlyConnected.first,
                   let identity = try? await verify(row.serial, transportID: row.transportID) {
                    guard generation == run else { return }
                    verifiedEntries[row.serial] = VerifiedEntry(identity: identity, transportID: row.transportID)
                    recordKnownFromConnectedRow(row, identity: identity)
                    record("Verified \(identity.displayName) (\(row.serial)) before QR scan completed.")
                    await refreshInventory(includeTailscale: false, run: run)
                    guard generation == run else { return }
                    pairingPhase = .succeeded
                    pairingStatus = "Connected \(identity.displayName)"
                    recordTerminalResult("ready", device: identity.model, serial: row.serial)
                    return
                }
            }
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }
        guard let pairing else {
            throw Failure(message: "QR expired. Keep both devices on the same Wi-Fi and retry.")
        }

        pairingPhase = .pairing
        pairingStatus = "Pairing…"
        record("Discovered scanned phone; pairing.")
        let result = try await adb(["pair", pairing.endpoint], input: password + "\n", timeout: 30)
        guard result.contains("Successfully paired") else {
            throw Failure(message: "Phone did not confirm pairing. Retry with a fresh QR code.")
        }

        qrPayload = nil
        pairingPhase = .connecting
        pairingStatus = "Verifying connection…"
        record("Pairing confirmed. Looking for the separate debugging service.")

        let nonEmptyGuid = result.range(of: "guid=").flatMap { range -> String? in
            let parsed = String(result[range.upperBound...])
                .components(separatedBy: CharacterSet(charactersIn: "] \r\n"))
                .first ?? ""
            return parsed.isEmpty ? nil : parsed
        }
        let expectedPairedHW = nonEmptyGuid.flatMap(Self.hardwareSerial(fromMdnsName:))

        let connectionDeadline = Date().addingTimeInterval(45)
        while Date() < connectionDeadline {
            try Task.checkCancellation()
            guard generation == run else { return }
            if let raw = try? await adb(["devices", "-l"], timeout: 5) {
                guard generation == run else { return }
                let autoRows = Self.deviceRows(raw).filter {
                    $0.state == "device" && Self.isNetworkSerial($0.serial)
                        && Self.matchesPairedDevice($0.serial, host: pairing.host, guid: nonEmptyGuid)
                }
                for row in autoRows {
                    if let identity = try? await verify(row.serial, transportID: row.transportID) {
                        guard generation == run else { return }
                        if let expectedPairedHW, identity.hardwareSerial != expectedPairedHW { continue }
                        verifiedEntries[row.serial] = VerifiedEntry(identity: identity, transportID: row.transportID)
                        recordKnownFromConnectedRow(row, identity: identity)
                        record("Paired and verified \(identity.displayName) (\(row.serial)).")
                        await refreshInventory(includeTailscale: false, run: run)
                        guard generation == run else { return }
                        pairingPhase = .succeeded
                        pairingStatus = "Connected \(identity.displayName)"
                        recordTerminalResult("ready", device: identity.model, serial: row.serial)
                        return
                    }
                }
            }
            let found = try await services()
            let matches = found.filter { item in
                guard item.type == "_adb-tls-connect._tcp", item.endpoint != pairing.endpoint else { return false }
                if let nonEmptyGuid {
                    return item.name.hasPrefix(nonEmptyGuid)
                }
                return item.host == pairing.host
            }
            for connection in matches {
                do {
                    let preRows = try? Self.deviceRows(await adb(["devices", "-l"], timeout: 5))
                    let connectOut = try await adb(["connect", connection.endpoint], timeout: 10)
                    let postRows = (try? Self.deviceRows(await adb(["devices", "-l"], timeout: 5))) ?? []
                    let observedTID = postRows.first { $0.serial == connection.endpoint && $0.state == "device" }?.transportID
                    let identity = try await verify(connection.endpoint, transportID: observedTID)
                    guard generation == run else { return }
                    let expectedHW = expectedPairedHW ?? Self.hardwareSerial(fromMdnsName: connection.name)
                    if let expectedHW, identity.hardwareSerial != expectedHW {
                        record("Rejected \(connection.endpoint): paired hardware serial mismatch.")
                        let createdByUs = preRows != nil
                            && !(preRows!.contains { $0.serial == connection.endpoint })
                            && !connectOut.lowercased().contains("already connected")
                        if createdByUs {
                            _ = try? await adb(["disconnect", connection.endpoint], timeout: 5)
                        }
                        continue
                    }
                    verifiedEntries[connection.endpoint] = VerifiedEntry(identity: identity, transportID: observedTID)
                    let stableID = identity.hardwareSerial
                        ?? Self.hardwareSerial(fromMdnsName: connection.name)
                        ?? connection.name
                    upsertKnownDevice(
                        id: stableID,
                        displayName: identity.displayName,
                        model: identity.model,
                        hardwareSerial: identity.hardwareSerial ?? Self.hardwareSerial(fromMdnsName: connection.name),
                        mdnsServiceName: connection.name,
                        tailnetIP: nil,
                        tailnetName: nil,
                        lastEndpoint: connection.endpoint,
                        autoConnectOverride: nil,
                        connectedNow: true
                    )
                    record("Paired and verified \(identity.displayName) (\(connection.endpoint)).")
                    await refreshInventory(includeTailscale: false, run: run)
                    guard generation == run else { return }
                    pairingPhase = .succeeded
                    pairingStatus = "Connected \(identity.displayName)"
                    recordTerminalResult("ready", device: identity.model, serial: connection.endpoint)
                    return
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    record("Connection not ready; retrying within the connection deadline.")
                }
            }
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }
        throw Failure(message: "Paired, but the debugging connection did not verify. Check Wireless debugging and retry.")
    }

    private func recordKnownFromConnectedRow(_ row: DeviceRow, identity: VerifiedIdentity) {
        let mdnsName = Self.mdnsServiceName(fromSerial: row.serial)
        let host = Self.host(fromEndpoint: row.serial)
        let matchingPeer = host.flatMap { h in tailnetPeers.first { $0.address == h } }
        let matchedService = mdnsName.flatMap { name in
            latestServices.first { $0.type == "_adb-tls-connect._tcp" && $0.name == name }
        } ?? latestServices.first { service in
            guard service.type == "_adb-tls-connect._tcp" && service.endpoint == row.serial else { return false }
            if let verifiedHW = identity.hardwareSerial,
               let serviceHW = Self.hardwareSerial(fromMdnsName: service.name),
               verifiedHW != serviceHW {
                return false
            }
            return true
        }
        let hwSerial = identity.hardwareSerial
            ?? mdnsName.flatMap(Self.hardwareSerial(fromMdnsName:))
            ?? (!Self.isNetworkSerial(row.serial) ? row.serial : nil)
        let stableID = hwSerial ?? mdnsName ?? matchingPeer.map { "tailnet:\($0.address)" } ?? row.serial
        upsertKnownDevice(
            id: stableID,
            displayName: identity.displayName,
            model: identity.model,
            hardwareSerial: hwSerial,
            mdnsServiceName: mdnsName ?? matchedService?.name,
            tailnetIP: matchingPeer?.address,
            tailnetName: matchingPeer?.name,
            lastEndpoint: Self.isNetworkSerial(row.serial) ? (matchedService?.endpoint ?? (row.serial.contains(":") ? row.serial : nil)) : nil,
            autoConnectOverride: nil,
            connectedNow: true
        )
    }

    private func upsertKnownDevice(
        id: String,
        displayName: String,
        model: String?,
        hardwareSerial: String?,
        mdnsServiceName: String?,
        tailnetIP: String?,
        tailnetName: String?,
        lastEndpoint: String?,
        autoConnectOverride: Bool?,
        connectedNow: Bool
    ) {
        let before = knownDevices
        knownDevices = Self.mergingKnownDevices(
            before,
            id: id,
            displayName: displayName,
            model: model,
            hardwareSerial: hardwareSerial,
            mdnsServiceName: mdnsServiceName,
            tailnetIP: tailnetIP,
            tailnetName: tailnetName,
            lastEndpoint: lastEndpoint,
            autoConnectOverride: autoConnectOverride,
            connectedNow: connectedNow
        )
        // Migrate any pending launch auto-connect IDs whose temporary ID upgraded into a merged canonical ID.
        if let canonical = knownDevices.first(where: {
            $0.id == id || (hardwareSerial != nil && $0.hardwareSerial == hardwareSerial) || (tailnetIP != nil && $0.tailnetIP == tailnetIP)
        }) {
            let removedIDs = Set(before.map(\.id)).subtracting(knownDevices.map(\.id))
            for oldID in removedIDs where pendingLaunchAutoConnectIDs.remove(oldID) != nil {
                pendingLaunchAutoConnectIDs.insert(canonical.id)
            }
        }
        Self.saveKnownDevices(knownDevices, to: defaults)
    }

    private func companionPhysicalKey(forDeviceID deviceID: String) -> String? {
        guard let device = devices.first(where: { $0.id == deviceID }) else { return nil }
        return device.hardwareSerial ?? device.id
    }

    private func rebuildDevices() {
        let identitiesBySerial = verifiedEntries.mapValues(\.identity)
        devices = Self.reconcileDevices(
            rows: latestRows,
            services: latestServices,
            tailnetPeers: tailnetPeers,
            knownDevices: knownDevices,
            verifiedIdentities: identitiesBySerial,
            busyStates: busyStates,
            companionStates: companionStates,
            rowErrors: rowErrors
        )
    }

    private func scheduleCompanionChecks(run: UUID) {
        let connectedIDs = Set(devices.filter { $0.state == .connected }.map(\.id))
        // Cancel checks and clear cached companion state for devices that are no longer connected.
        for (id, task) in companionTasks where !connectedIDs.contains(id) {
            task.cancel()
            companionTasks.removeValue(forKey: id)
        }
        companionStates = companionStates.filter { connectedIDs.contains($0.key) }
        for device in devices where device.state == .connected {
            guard let serial = device.adbSerial else { continue }
            let physicalKey = device.hardwareSerial ?? device.id
            guard !grantingPhysicalKeys.contains(physicalKey) else { continue }
            let current = companionStates[device.id] ?? .unknown
            guard current == .unknown, companionTasks[device.id] == nil else { continue }
            let deviceID = device.id
            let transportID = device.transportID
            let epoch = companionEpochs[physicalKey, default: 0]
            companionTasks[deviceID] = Task { [weak self] in
                guard let self else { return }
                await self.checkCompanion(deviceID: deviceID, serial: serial, transportID: transportID, physicalKey: physicalKey, epoch: epoch, run: run)
                if self.generation == run {
                    self.companionTasks.removeValue(forKey: deviceID)
                }
            }
        }
    }

    private func checkCompanion(deviceID: String, serial: String, transportID: String?, physicalKey: String, epoch: Int, run: UUID) async {
        let target = Self.targetArgs(serial: serial, transportID: transportID)
        do {
            let packages = try await adb(target + ["shell", "pm", "list", "packages", Self.companionPackage], timeout: 8)
            guard generation == run, companionEpochs[physicalKey, default: 0] == epoch else { return }
            guard Self.listsPackage(packages, Self.companionPackage) else {
                applyCompanionState(.notInstalled, deviceID: deviceID, physicalKey: physicalKey)
                return
            }
            let dump = try await adb(target + ["shell", "dumpsys", "package", Self.companionPackage], timeout: 8)
            guard generation == run, companionEpochs[physicalKey, default: 0] == epoch else { return }
            let state: Companion = Self.hasSecureSettingsGrant(dump) ? .granted : .needsGrant
            applyCompanionState(state, deviceID: deviceID, physicalKey: physicalKey)
            record("Phone companion (\(serial)): \(state == .granted ? "controls allowed" : "needs permission").")
        } catch {
            if generation == run, companionEpochs[physicalKey, default: 0] == epoch {
                companionStates[deviceID] = .unknown
                rebuildDevices()
            }
        }
    }

    private func applyCompanionState(_ state: Companion, deviceID: String, physicalKey: String) {
        companionStates[deviceID] = state
        // Synchronize companion status across USB and wireless rows representing the same physical phone.
        for other in devices where other.id != deviceID && other.state == .connected && (other.hardwareSerial ?? other.id) == physicalKey {
            companionStates[other.id] = state
        }
        rebuildDevices()
    }

    private func verify(_ serial: String, transportID: String? = nil) async throws -> VerifiedIdentity {
        let target = Self.targetArgs(serial: serial, transportID: transportID)
        let state = try await adb(target + ["get-state"], timeout: 5)
        guard state.trimmingCharacters(in: .whitespacesAndNewlines) == "device" else {
            throw Failure(message: "Device is not ready.")
        }
        let model = try await adb(target + ["shell", "getprop", "ro.product.model"], timeout: 5)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty else {
            throw Failure(message: "Device shell returned no identity.")
        }
        let rawName = (try? await adb(target + ["shell", "settings", "get", "global", "device_name"], timeout: 3))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let friendlyName = Self.cleanDeviceName(rawName) ?? model
        let rawSerial = (try? await adb(target + ["shell", "getprop", "ro.serialno"], timeout: 3))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let hardwareSerial = Self.cleanHardwareSerial(rawSerial)
        return VerifiedIdentity(displayName: friendlyName, model: model, hardwareSerial: hardwareSerial)
    }

    private static func targetArgs(serial: String, transportID: String?) -> [String] {
        if let transportID, !transportID.isEmpty {
            return ["-t", transportID]
        }
        return ["-s", serial]
    }

    private func services() async throws -> [Service] {
        var adbFound: [Service] = []
        do { adbFound = Self.parseServices(try await adb(["mdns", "services"], timeout: 3)) }
        catch is CancellationError { throw CancellationError() }
        catch { /* Native Bonjour remains available when ADB discovery is unhealthy. */ }
        return Self.mergeServices(bonjour: discovery?.services ?? [], adb: adbFound)
    }

    private static func randomHex(count: Int) throws -> String {
        var bytes = [UInt8](repeating: 0, count: count)
        guard SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess else {
            throw Failure(message: "Could not generate secure pairing credentials.")
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    // File-backed output avoids pipe deadlocks, including on unusually verbose ADB failures.
    private func adb(
        _ arguments: [String],
        input: String? = nil,
        timeout: TimeInterval = 15,
        executable: String? = nil
    ) async throws -> String {
        try Task.checkCancellation()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw Failure(message: "Unable to create a temporary ADB output file.")
        }
        defer { try? FileManager.default.removeItem(at: url) }
        let output = try FileHandle(forWritingTo: url)
        defer { try? output.close() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable ?? adbPath)
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = output
        var environment = ProcessInfo.processInfo.environment
        environment["ADB_MDNS_OPENSCREEN"] = "1"
        // Prevent any ADB server started by this app from blindly auto-attaching unchosen LAN phones.
        environment["ADB_MDNS_AUTO_CONNECT"] = "0"
        process.environment = environment
        let stdin = Pipe()
        process.standardInput = stdin
        try process.run()
        defer { if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) } }
        if let input { try stdin.fileHandleForWriting.write(contentsOf: Data(input.utf8)) }
        try? stdin.fileHandleForWriting.close()
        let deadline = Date().addingTimeInterval(timeout)
        do {
            while process.isRunning {
                try Task.checkCancellation()
                guard Date() < deadline else {
                    throw Failure(message: "ADB \(arguments.first ?? "command") timed out.")
                }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
        } catch {
            if process.isRunning { process.terminate() }
            // Give TERM a short grace period, then reap this child only (never the server).
            for _ in 0..<10 where process.isRunning { try? await Task.sleep(nanoseconds: 20_000_000) }
            if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
            throw error
        }
        try Task.checkCancellation()
        let text = String(data: try Data(contentsOf: url), encoding: .utf8) ?? ""
        guard process.terminationStatus == 0 else {
            // Pairing output is never copied to logs because it may contain credentials.
            throw Failure(message: "\(executable == nil ? "ADB" : "Command") \(arguments.first ?? "command") failed (exit \(process.terminationStatus)).")
        }
        return text
    }
}

// MARK: Pure Parsing, Persistence, Reconciliation & Tailscale Helpers

extension PairingEngine {
    nonisolated static func loadKnownDevices(from defaults: UserDefaults) -> [KnownDevice] {
        guard let data = defaults.data(forKey: "knownAndroidDevices.v1"),
              let decoded = try? JSONDecoder().decode([KnownDevice].self, from: data) else {
            return []
        }
        return decoded
    }

    static func saveKnownDevices(_ devices: [KnownDevice], to defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(devices) else { return }
        defaults.set(data, forKey: knownDevicesKey)
    }

    static func listsPackage(_ output: String, _ package: String) -> Bool {
        output.split(whereSeparator: \.isNewline).contains { $0.trimmingCharacters(in: .whitespaces) == "package:\(package)" }
    }

    static func hasSecureSettingsGrant(_ dumpsys: String) -> Bool {
        dumpsys.contains("android.permission.WRITE_SECURE_SETTINGS: granted=true")
    }

    nonisolated static func isEmulatorSerial(_ serial: String) -> Bool {
        serial.hasPrefix("emulator-")
    }

    nonisolated static func isNetworkSerial(_ serial: String) -> Bool {
        !isEmulatorSerial(serial) && (serial.contains(":") || serial.contains("._adb-tls-connect._tcp"))
    }

    nonisolated static func transport(of serial: String) -> String {
        if isEmulatorSerial(serial) { return "emulator" }
        return isNetworkSerial(serial) ? "wifi" : "usb"
    }

    nonisolated static func resolveADB(explicit: String? = nil, defaults: UserDefaults = .standard) -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = [
            explicit,
            defaults.string(forKey: selectedADBPathKey),
            ProcessInfo.processInfo.environment["ANDROID_HOME"].map { $0 + "/platform-tools/adb" },
            ProcessInfo.processInfo.environment["ANDROID_SDK_ROOT"].map { $0 + "/platform-tools/adb" },
            home + "/Library/Android/sdk/platform-tools/adb",
            "/opt/homebrew/bin/adb",
            "/usr/local/bin/adb"
        ].compactMap { $0 }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    nonisolated static let unansweredReason = "ADB lists it as ready, but it did not answer a shell command within 5 seconds. Wake the phone and check it is still on this network or cable."

    /// Why a transport that `adb devices` lists cannot be used yet, in words for the Details log and `--status`.
    nonisolated static func unusableReason(state: String) -> String {
        switch state {
        case "unauthorized": return "this Mac is not authorized. Unlock the phone and accept the debugging prompt, or pair again."
        case "authorizing": return "authorization is still in progress. Check the phone for a prompt."
        case "offline": return "the phone is not responding. Wake it, check it is on the same Wi-Fi, or turn Wireless debugging off and on."
        case "connecting": return "ADB is still connecting to it."
        case "no": return "ADB has no permission to open this USB device. Replug it and accept the prompt on the phone."
        case "recovery", "sideload", "bootloader", "rescue": return "it is in \(state) mode, not running Android."
        default: return "ADB reports it as \(state), which does not accept shell commands."
        }
    }

    nonisolated static func matchesPairedDevice(_ serial: String, host: String, guid: String?) -> Bool {
        if let guid, !guid.isEmpty, serial.hasPrefix(guid), serial.contains("._adb-tls-connect._tcp") {
            return true
        }
        guard let port = serial.lastIndex(of: ":") else { return false }
        let address = serial[..<port].trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return address == host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    }

    nonisolated static func mdnsServiceName(fromSerial serial: String) -> String? {
        guard let range = serial.range(of: "._adb-tls-connect._tcp") else { return nil }
        let prefix = String(serial[..<range.lowerBound])
        return prefix.isEmpty ? nil : prefix
    }

    /// Android names wireless debugging mDNS records `adb-<ro.serialno>-<random>`.
    nonisolated static func hardwareSerial(fromMdnsName name: String) -> String? {
        let base = mdnsServiceName(fromSerial: name) ?? name
        guard base.hasPrefix("adb-") else { return nil }
        let rest = String(base.dropFirst(4))
        guard let lastDash = rest.lastIndex(of: "-") else { return nil }
        let candidate = String(rest[..<lastDash])
        return candidate.isEmpty ? nil : candidate
    }

    static func host(fromEndpoint endpoint: String) -> String? {
        guard let colon = endpoint.lastIndex(of: ":") else { return nil }
        let host = String(endpoint[..<colon])
        return host.isEmpty ? nil : host
    }

    static func cleanDeviceName(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.caseInsensitiveCompare("null") != .orderedSame,
              !trimmed.contains("\n"),
              !trimmed.hasPrefix("Error"),
              !trimmed.contains("Exception") else { return nil }
        return trimmed
    }

    static func cleanHardwareSerial(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains(where: \.isWhitespace),
              trimmed.caseInsensitiveCompare("unknown") != .orderedSame else { return nil }
        return trimmed
    }

    nonisolated static func deviceRows(_ output: String) -> [DeviceRow] {
        output.split(separator: "\n").compactMap { line in
            let words = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            guard words.count >= 2,
                  !line.hasPrefix("List of devices"),
                  !line.hasPrefix("*"),
                  !line.hasPrefix("adb:") else { return nil }
            var model: String?
            var product: String?
            var device: String?
            var transportID: String?
            var isUSB = false
            for token in words.dropFirst(2) {
                if token.hasPrefix("model:") {
                    model = String(token.dropFirst(6)).replacingOccurrences(of: "_", with: " ")
                } else if token.hasPrefix("product:") {
                    product = String(token.dropFirst(8))
                } else if token.hasPrefix("device:") {
                    device = String(token.dropFirst(7))
                } else if token.hasPrefix("transport_id:") {
                    transportID = String(token.dropFirst(13))
                } else if token.hasPrefix("usb:") {
                    isUSB = true
                }
            }
            return DeviceRow(
                serial: words[0],
                state: words[1],
                model: model,
                product: product,
                device: device,
                transportID: transportID,
                isUSB: isUSB
            )
        }
    }

    nonisolated static func parseServices(_ output: String) -> [Service] {
        output.split(separator: "\n").compactMap { line in
            let words = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            guard words.count == 3,
                  words[1].hasPrefix("_adb-tls-"),
                  let colon = words[2].lastIndex(of: ":") else { return nil }
            return Service(
                name: words[0],
                type: words[1].trimmingCharacters(in: CharacterSet(charactersIn: ".")),
                endpoint: words[2],
                host: String(words[2][..<colon])
            )
        }
    }

    static func mergeServices(bonjour: [Service], adb: [Service]) -> [Service] {
        var result: [Service] = []
        var seen = Set<String>()
        for item in bonjour + adb {
            let key = "\(item.type)|\(item.name)|\(item.endpoint)"
            if seen.insert(key).inserted {
                result.append(item)
            }
        }
        return result
    }

    static func mergingKnownDevices(
        _ existingDevices: [KnownDevice],
        id: String,
        displayName: String,
        model: String?,
        hardwareSerial: String?,
        mdnsServiceName: String?,
        tailnetIP: String?,
        tailnetName: String?,
        lastEndpoint: String?,
        autoConnectOverride: Bool?,
        connectedNow: Bool
    ) -> [KnownDevice] {
        var result = existingDevices
        let matchingIndices = result.indices.filter { idx in
            let existing = result[idx]
            guard !knownConflicts(existing, hwSerial: hardwareSerial, mdnsName: mdnsServiceName, tailnetIP: tailnetIP) else {
                return false
            }
            return existing.id == id
                || (hardwareSerial != nil && (existing.hardwareSerial == hardwareSerial || existing.id == hardwareSerial))
                || (mdnsServiceName != nil && existing.mdnsServiceName == mdnsServiceName)
                || (tailnetIP != nil && existing.tailnetIP == tailnetIP)
        }
        if let firstIdx = matchingIndices.first {
            let matches = matchingIndices.map { result[$0] }
            let mergedHW = hardwareSerial ?? matches.compactMap(\.hardwareSerial).first
            var canonicalID = matches[0].id
            if let mergedHW, !mergedHW.isEmpty,
               (canonicalID.hasPrefix("tailnet:") || canonicalID.contains(":") || canonicalID.hasPrefix("adb-")) {
                canonicalID = mergedHW
            } else if let stableExisting = matches.first(where: { !$0.id.hasPrefix("tailnet:") && !$0.id.contains(":") && !$0.id.hasPrefix("adb-") }) {
                canonicalID = stableExisting.id
            }
            let merged = KnownDevice(
                id: canonicalID,
                displayName: !displayName.isEmpty ? displayName : matches[0].displayName,
                model: (model.flatMap { $0.isEmpty ? nil : $0 }) ?? matches.compactMap(\.model).first,
                hardwareSerial: mergedHW,
                mdnsServiceName: (mdnsServiceName.flatMap { $0.isEmpty ? nil : $0 }) ?? matches.compactMap(\.mdnsServiceName).first,
                tailnetIP: (tailnetIP.flatMap { $0.isEmpty ? nil : $0 }) ?? matches.compactMap(\.tailnetIP).first,
                tailnetName: (tailnetName.flatMap { $0.isEmpty ? nil : $0 }) ?? matches.compactMap(\.tailnetName).first,
                lastEndpoint: (lastEndpoint.flatMap { $0.isEmpty ? nil : $0 }) ?? matches.compactMap(\.lastEndpoint).first,
                autoConnect: autoConnectOverride ?? matches.contains(where: \.autoConnect),
                lastConnectedAt: connectedNow ? Date() : matches.compactMap(\.lastConnectedAt).max()
            )
            result[firstIdx] = merged
            for idx in matchingIndices.dropFirst().reversed() {
                result.remove(at: idx)
            }
        } else {
            result.append(KnownDevice(
                id: hardwareSerial ?? id,
                displayName: displayName,
                model: model,
                hardwareSerial: hardwareSerial,
                mdnsServiceName: mdnsServiceName,
                tailnetIP: tailnetIP,
                tailnetName: tailnetName,
                lastEndpoint: lastEndpoint,
                autoConnect: autoConnectOverride ?? false,
                lastConnectedAt: connectedNow ? Date() : nil
            ))
        }
        return result
    }

    static func knownConflicts(_ known: KnownDevice, hwSerial: String?, mdnsName: String?, tailnetIP: String?) -> Bool {
        if let hwSerial, let existingHW = known.hardwareSerial, hwSerial != existingHW {
            return true
        }
        if let tailnetIP, let existingIP = known.tailnetIP, tailnetIP != existingIP {
            return true
        }
        if let mdnsName, let existingMdns = known.mdnsServiceName, mdnsName != existingMdns {
            // Allow mDNS suffix rotation only when hardware serials are both present and equal.
            if let hwSerial, let existingHW = known.hardwareSerial, hwSerial == existingHW {
                return false
            }
            return true
        }
        return false
    }

    /// Reconciles ADB transports, LAN mDNS connect records, own online Tailscale Android peers,
    /// and saved known devices into a deduplicated, sorted device list.
    static func reconcileDevices(
        rows: [DeviceRow],
        services: [Service],
        tailnetPeers: [TailnetPhone],
        knownDevices: [KnownDevice],
        verifiedIdentities: [String: VerifiedIdentity],
        busyStates: [String: DeviceConnectionState],
        companionStates: [String: Companion],
        rowErrors: [String: String]
    ) -> [DiscoveredDevice] {
        let connectServices = services.filter { $0.type == "_adb-tls-connect._tcp" }
        var list: [DiscoveredDevice] = []

        func findKnown(hwSerial: String?, mdnsName: String?, tailnetIP: String?) -> KnownDevice? {
            if let hwSerial, let match = knownDevices.first(where: {
                ($0.hardwareSerial == hwSerial || $0.id == hwSerial)
                    && !knownConflicts($0, hwSerial: hwSerial, mdnsName: mdnsName, tailnetIP: tailnetIP)
            }) {
                return match
            }
            if let mdnsName, let match = knownDevices.first(where: {
                $0.mdnsServiceName == mdnsName
                    && !knownConflicts($0, hwSerial: hwSerial, mdnsName: mdnsName, tailnetIP: tailnetIP)
            }) {
                return match
            }
            if let tailnetIP, let match = knownDevices.first(where: {
                $0.tailnetIP == tailnetIP
                    && !knownConflicts($0, hwSerial: hwSerial, mdnsName: mdnsName, tailnetIP: tailnetIP)
            }) {
                return match
            }
            return nil
        }

        // 1. Listed ADB transports (connected, unauthorized, offline), excluding emulators.
        // USB transports stay distinct from wireless rows so wireless Connect and star stay accessible.
        for row in rows where !isEmulatorSerial(row.serial) {
            let network = isNetworkSerial(row.serial)
            let mdnsName = mdnsServiceName(fromSerial: row.serial)
            let verified = verifiedIdentities[row.serial]
            let matchedService = network ? (
                mdnsName.flatMap { name in connectServices.first { $0.name == name } }
                    ?? connectServices.first { service in
                        guard service.endpoint == row.serial else { return false }
                        if let verifiedHW = verified?.hardwareSerial,
                           let serviceHW = hardwareSerial(fromMdnsName: service.name),
                           verifiedHW != serviceHW {
                            return false
                        }
                        return true
                    }
            ) : nil
            let endpoint = network ? (matchedService?.endpoint ?? (row.serial.contains(":") ? row.serial : nil)) : nil
            let endpointHost = endpoint.flatMap(host(fromEndpoint:))
            let hwSerial = verified?.hardwareSerial
                ?? mdnsName.flatMap(hardwareSerial(fromMdnsName:))
                ?? matchedService.flatMap { hardwareSerial(fromMdnsName: $0.name) }
                ?? (!network ? row.serial : nil)

            let peerByIP = endpointHost.flatMap { h in tailnetPeers.first { $0.address == h } }
            let known = findKnown(
                hwSerial: hwSerial,
                mdnsName: network ? (mdnsName ?? matchedService?.name) : nil,
                tailnetIP: peerByIP?.address
            )
            // Permit Tailscale metadata/fallback only for a currently online eligible peer.
            let eligiblePeer = peerByIP ?? (network ? known?.tailnetIP.flatMap { ip in
                tailnetPeers.first { $0.address == ip }
            } : nil)

            let transport: TransportKind
            if !network {
                transport = .usb
            } else if peerByIP != nil || (endpointHost != nil && endpointHost == eligiblePeer?.address) {
                transport = .tailscale
            } else {
                transport = .wifi
            }

            let baseState: DeviceConnectionState
            switch row.state {
            case "device":
                baseState = verified != nil ? .connected : .available
            case "unauthorized", "authorizing":
                baseState = .unauthorized
            default:
                baseState = .offline
            }

            let stableID: String
            if !network {
                stableID = "usb:\(row.serial)"
            } else {
                stableID = known?.id ?? hwSerial ?? mdnsName ?? peerByIP.map { "tailnet:\($0.address)" } ?? row.serial
            }
            let displayName = verified?.displayName
                ?? known?.displayName
                ?? eligiblePeer?.name
                ?? row.model
                ?? mdnsName
                ?? row.serial
            let model = verified?.model ?? known?.model ?? row.model

            let resolvedState = busyStates[stableID] ?? baseState
            let item = DiscoveredDevice(
                id: stableID,
                displayName: displayName,
                model: model,
                transport: transport,
                state: resolvedState,
                adbSerial: row.serial,
                transportID: row.transportID,
                wirelessSerials: network ? [row.serial] : [],
                wirelessTransportIDs: network ? [row.serial: row.transportID] : [:],
                endpoint: endpoint,
                mdnsServiceName: network ? (mdnsName ?? matchedService?.name ?? known?.mdnsServiceName) : nil,
                tailnetIP: eligiblePeer?.address,
                tailnetName: eligiblePeer?.name,
                hardwareSerial: hwSerial ?? known?.hardwareSerial,
                isKnown: known != nil || eligiblePeer != nil || verified != nil,
                autoConnect: network ? (known?.autoConnect ?? false) : false,
                companion: companionStates[stableID] ?? .unknown,
                errorMessage: rowErrors[stableID]
            )
            // Deduplicate if the same physical phone is attached over multiple wireless transports (e.g. mDNS + ip:port).
            if let existingIdx = list.firstIndex(where: { $0.id == item.id }) {
                var merged = list[existingIdx]
                if !merged.isConnected && item.isConnected {
                    let priorWireless = merged.wirelessSerials
                    let priorTransportIDs = merged.wirelessTransportIDs
                    merged = item
                    for serial in priorWireless where !merged.wirelessSerials.contains(serial) {
                        merged.wirelessSerials.append(serial)
                    }
                    for (serial, tid) in priorTransportIDs where merged.wirelessTransportIDs[serial] == nil {
                        merged.wirelessTransportIDs[serial] = tid
                    }
                } else {
                    for serial in item.wirelessSerials where !merged.wirelessSerials.contains(serial) {
                        merged.wirelessSerials.append(serial)
                    }
                    for (serial, tid) in item.wirelessTransportIDs {
                        merged.wirelessTransportIDs[serial] = tid
                    }
                    if merged.endpoint == nil { merged.endpoint = item.endpoint }
                    if merged.mdnsServiceName == nil { merged.mdnsServiceName = item.mdnsServiceName }
                    if merged.tailnetIP == nil { merged.tailnetIP = item.tailnetIP }
                    if merged.tailnetName == nil { merged.tailnetName = item.tailnetName }
                }
                list[existingIdx] = merged
            } else {
                list.append(item)
            }
        }

        // 2. Discovered LAN mDNS `_adb-tls-connect._tcp` services not already attached wirelessly.
        var seenMdns = Set<String>()
        for service in connectServices {
            guard seenMdns.insert(service.name).inserted else { continue }
            let hwSerial = hardwareSerial(fromMdnsName: service.name)
            if let idx = list.firstIndex(where: { existing in
                guard existing.transport != .usb else { return false }
                if existing.mdnsServiceName == service.name { return true }
                if let hwSerial, existing.hardwareSerial == hwSerial { return true }
                if existing.endpoint == service.endpoint {
                    if let hwSerial, let existingHW = existing.hardwareSerial, hwSerial != existingHW {
                        return false
                    }
                    return true
                }
                return false
            }) {
                // Preserve active connected transport metadata (e.g. an active Tailscale endpoint);
                // only fill missing endpoint or refresh a non-connected / offline row.
                if !list[idx].isConnected || list[idx].endpoint == nil {
                    list[idx].endpoint = service.endpoint
                }
                if list[idx].mdnsServiceName == nil { list[idx].mdnsServiceName = service.name }
                if list[idx].state == .offline && busyStates[list[idx].id] == nil {
                    list[idx].state = .available
                }
                continue
            }
            let known = findKnown(
                hwSerial: hwSerial,
                mdnsName: service.name,
                tailnetIP: nil
            )
            let eligiblePeer = known?.tailnetIP.flatMap { ip in
                tailnetPeers.first { $0.address == ip }
            }
            let stableID = known?.id ?? hwSerial ?? service.name
            let displayName = known?.displayName ?? eligiblePeer?.name ?? service.name
            let resolvedState = busyStates[stableID] ?? .available
            list.append(DiscoveredDevice(
                id: stableID,
                displayName: displayName,
                model: known?.model,
                transport: .wifi,
                state: resolvedState,
                adbSerial: nil,
                transportID: nil,
                wirelessSerials: [],
                wirelessTransportIDs: [:],
                endpoint: service.endpoint,
                mdnsServiceName: service.name,
                tailnetIP: eligiblePeer?.address,
                tailnetName: eligiblePeer?.name,
                hardwareSerial: hwSerial ?? known?.hardwareSerial,
                isKnown: known != nil || eligiblePeer != nil,
                autoConnect: known?.autoConnect ?? false,
                companion: .unknown,
                errorMessage: rowErrors[stableID]
            ))
        }

        // 3. Own online Android Tailscale peers not already listed wirelessly via stable peer/known identity.
        for peer in tailnetPeers {
            let known = findKnown(
                hwSerial: nil,
                mdnsName: nil,
                tailnetIP: peer.address
            )
            if let idx = list.firstIndex(where: { existing in
                guard existing.transport != .usb else { return false }
                return existing.tailnetIP == peer.address || (known != nil && existing.id == known!.id)
            }) {
                if list[idx].tailnetIP == nil { list[idx].tailnetIP = peer.address }
                if list[idx].tailnetName == nil { list[idx].tailnetName = peer.name }
                if list[idx].state == .offline && busyStates[list[idx].id] == nil {
                    list[idx].state = .available
                }
                continue
            }
            let stableID = known?.id ?? "tailnet:\(peer.address)"
            let resolvedState = busyStates[stableID] ?? .available
            list.append(DiscoveredDevice(
                id: stableID,
                displayName: known?.displayName ?? peer.name,
                model: known?.model,
                transport: .tailscale,
                state: resolvedState,
                adbSerial: nil,
                transportID: nil,
                wirelessSerials: [],
                wirelessTransportIDs: [:],
                endpoint: nil,
                mdnsServiceName: known?.mdnsServiceName,
                tailnetIP: peer.address,
                tailnetName: peer.name,
                hardwareSerial: known?.hardwareSerial,
                isKnown: true,
                autoConnect: known?.autoConnect ?? false,
                companion: .unknown,
                errorMessage: rowErrors[stableID]
            ))
        }

        return list.sorted { lhs, rhs in
            if lhs.isConnected != rhs.isConnected { return lhs.isConnected }
            if lhs.autoConnect != rhs.autoConnect { return lhs.autoConnect }
            if lhs.isKnown != rhs.isKnown { return lhs.isKnown }
            return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
        }
    }

    static func tailscaleExecutable() -> String? {
        ["/Applications/Tailscale.app/Contents/MacOS/Tailscale", "/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Online Android peers owned by the same Tailscale user, so other people's shared devices are never probed.
    static func ownAndroidPeers(fromTailscaleStatus data: Data) -> [TailnetPhone] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let me = root["Self"] as? [String: Any], let myUser = me["UserID"] as? NSNumber,
              let peers = root["Peer"] as? [String: [String: Any]] else { return [] }
        return peers.values.compactMap { peer in
            guard (peer["OS"] as? String)?.lowercased() == "android", peer["Online"] as? Bool == true,
                  (peer["UserID"] as? NSNumber) == myUser,
                  let ip = (peer["TailscaleIPs"] as? [String])?.first(where: { !$0.contains(":") }) else { return nil }
            let name = (peer["HostName"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? ip
            return TailnetPhone(name: name, address: ip)
        }.sorted { $0.name < $1.name }
    }

    /// Non-blocking connect scan in batches on a background thread. Closed ports answer with a
    /// reset almost immediately over a direct tailnet path, so a full sweep takes seconds.
    nonisolated static func openPorts(host: String, ports: ClosedRange<UInt16>, timeoutMs: Int32 = 700) async -> [UInt16] {
        await Task.detached(priority: .userInitiated) { () -> [UInt16] in
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            guard inet_pton(AF_INET, host, &address.sin_addr) == 1 else { return [] }
            var limit = rlimit(); getrlimit(RLIMIT_NOFILE, &limit)
            if limit.rlim_cur < 4096 { limit.rlim_cur = min(4096, limit.rlim_max); setrlimit(RLIMIT_NOFILE, &limit) }
            getrlimit(RLIMIT_NOFILE, &limit)
            let batchSize = max(64, min(1024, Int(limit.rlim_cur) - 128))
            var open: [UInt16] = []
            var all = Array(ports)[...]
            while !all.isEmpty {
                if Task.isCancelled { break }
                let batch = all.prefix(batchSize); all = all.dropFirst(batch.count)
                var fds: [pollfd] = []; var fdPorts: [UInt16] = []
                for port in batch {
                    let fd = socket(AF_INET, SOCK_STREAM, 0)
                    guard fd >= 0 else { continue }
                    _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
                    var target = address; target.sin_port = port.bigEndian
                    let result = withUnsafePointer(to: &target) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                    if result == 0 { open.append(port); close(fd); continue }
                    guard errno == EINPROGRESS else { close(fd); continue }
                    fds.append(pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)); fdPorts.append(port)
                }
                let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000)
                var pending = Set(fds.indices)
                while !pending.isEmpty, Date() < deadline {
                    var current = pending.map { fds[$0] }; let indices = Array(pending)
                    let remaining = Int32(max(1, deadline.timeIntervalSinceNow * 1000))
                    guard poll(&current, nfds_t(current.count), remaining) > 0 else { break }
                    for (slot, index) in indices.enumerated() where current[slot].revents != 0 {
                        pending.remove(index)
                        var error: Int32 = 0; var length = socklen_t(MemoryLayout<Int32>.size)
                        getsockopt(fds[index].fd, SOL_SOCKET, SO_ERROR, &error, &length)
                        if error == 0 && current[slot].revents & Int16(POLLOUT) != 0 { open.append(fdPorts[index]) }
                    }
                }
                fds.forEach { close($0.fd) }
            }
            return open.sorted()
        }.value
    }
}

@MainActor
final class BonjourDiscovery: NSObject, @preconcurrency NetServiceBrowserDelegate, @preconcurrency NetServiceDelegate {
    private var browsers: [NetServiceBrowser] = []
    private var pending: [NetService] = []
    private(set) var services: [PairingEngine.Service] = []
    var onChange: (() -> Void)?

    func start() {
        for type in ["_adb-tls-pairing._tcp.", "_adb-tls-connect._tcp."] {
            let browser = NetServiceBrowser(); browser.delegate = self
            browsers.append(browser); browser.searchForServices(ofType: type, inDomain: "local.")
        }
    }

    func stop() {
        onChange = nil
        browsers.forEach { $0.stop(); $0.delegate = nil }
        pending.forEach { $0.stop(); $0.delegate = nil }
        browsers.removeAll(); pending.removeAll(); services.removeAll()
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        pending.append(service); service.delegate = self; service.resolve(withTimeout: 5)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        services.removeAll { $0.name == service.name && $0.type == service.type.trimmingCharacters(in: CharacterSet(charactersIn: ".")) }
        onChange?()
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        guard let hostName = sender.hostName, sender.port > 0 else { return }
        // Prefer numeric IPv4 to avoid a second hostname-resolution dependency in ADB.
        let numericHost: String? = sender.addresses?.compactMap { data -> String? in
            data.withUnsafeBytes { buffer -> String? in
                guard let pointer = buffer.baseAddress, data.count >= MemoryLayout<sockaddr>.size else { return nil }
                let address = pointer.assumingMemoryBound(to: sockaddr.self)
                guard address.pointee.sa_family == AF_INET else { return nil }
                var output = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                guard getnameinfo(address, socklen_t(data.count), &output, socklen_t(output.count), nil, 0, NI_NUMERICHOST) == 0 else { return nil }
                return String(decoding: output.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            }
        }.first
        let host = numericHost ?? hostName
        let type = sender.type.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        services.removeAll { $0.name == sender.name && $0.type == type }
        services.append(.init(name: sender.name, type: type, endpoint: "\(host):\(sender.port)", host: host))
        onChange?()
    }
}
