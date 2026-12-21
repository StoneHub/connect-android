import Foundation

@main struct EngineTests {
    @MainActor static func main() async throws {
        let suiteName = "connect-android-tests-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // 1. Transport inventory parsing & metadata extraction.
        let rows = PairingEngine.deviceRows("""
        List of devices attached
        adb-R5CY74DR4DN-zZHLlm._adb-tls-connect._tcp device product:b7suew model:SM_F766U1 device:b7s transport_id:2
        other unauthorized
        stale offline
        usb12345 device usb:1-1 model:Pixel_6a transport_id:3
        """)
        precondition(rows.count == 4, "Transport inventory must retain unready transports")
        precondition(rows[0].model == "SM F766U1")
        precondition(rows[3].isUSB && rows[3].model == "Pixel 6a")
        precondition(PairingEngine.mdnsServiceName(fromSerial: rows[0].serial) == "adb-R5CY74DR4DN-zZHLlm")
        precondition(PairingEngine.hardwareSerial(fromMdnsName: "adb-R5CY74DR4DN-zZHLlm") == "R5CY74DR4DN")
        precondition(PairingEngine.hardwareSerial(fromMdnsName: "adb-RFGL7122PBK-kMJolz") == "RFGL7122PBK")

        // 2. Service parsing & port isolation.
        let services = PairingEngine.parseServices("""
        List of discovered mdns services
        studio-selected _adb-tls-pairing._tcp. 192.168.1.2:37111
        adb-phone _adb-tls-connect._tcp 192.168.1.2:38222
        other _adb._tcp 192.168.1.3:5555
        """)
        precondition(services.count == 2)
        precondition(services[0].endpoint != services[1].endpoint, "Pairing and connection ports are distinct")
        precondition(services[0].host == services[1].host)

        // 3. Multi-source deduplication by stable identity (not display name), emulator exclusion, USB+Wi-Fi independence, stale Tailscale IP suppression.
        let knownFold = PairingEngine.KnownDevice(
            id: "RFGL7122PBK",
            displayName: "MONROE's Z Fold8 Ultra",
            model: "SM-F976U",
            hardwareSerial: "RFGL7122PBK",
            mdnsServiceName: "adb-RFGL7122PBK-kMJolz",
            tailnetIP: "100.118.229.7",
            tailnetName: "MONROE's Z Fold8 Ultra",
            lastEndpoint: "192.168.50.46:42673",
            autoConnect: true,
            lastConnectedAt: nil
        )
        let reconciled = PairingEngine.reconcileDevices(
            rows: [
                PairingEngine.DeviceRow(
                    serial: "adb-RFGL7122PBK-kMJolz._adb-tls-connect._tcp",
                    state: "device",
                    model: "SM F976U",
                    product: nil,
                    device: nil,
                    transportID: "1",
                    isUSB: false
                ),
                PairingEngine.DeviceRow(
                    serial: "emulator-5554",
                    state: "device",
                    model: "sdk_gphone64_arm64",
                    product: nil,
                    device: nil,
                    transportID: "2",
                    isUSB: false
                )
            ],
            services: [
                .init(name: "adb-RFGL7122PBK-kMJolz", type: "_adb-tls-connect._tcp", endpoint: "192.168.50.46:42673", host: "192.168.50.46"),
                .init(name: "adb-R5CY74DR4DN-zZHLlm", type: "_adb-tls-connect._tcp", endpoint: "192.168.50.182:43627", host: "192.168.50.182")
            ],
            tailnetPeers: [
                .init(name: "MONROE's Z Fold8 Ultra", address: "100.118.229.7"),
                .init(name: "Pixel 6a", address: "100.102.124.43")
            ],
            knownDevices: [knownFold],
            verifiedIdentities: [
                "adb-RFGL7122PBK-kMJolz._adb-tls-connect._tcp": .init(
                    displayName: "MONROE's Z Fold8 Ultra",
                    model: "SM-F976U",
                    hardwareSerial: "RFGL7122PBK"
                )
            ],
            busyStates: [:],
            companionStates: [:],
            rowErrors: [:]
        )
        precondition(reconciled.count == 3, "Fold8 (deduped via stable hardwareSerial + tailnetIP), Pixel 6a (Tailscale), and Flip7 (mDNS) must be 3 devices, excluding emulator")
        precondition(reconciled[0].displayName == "MONROE's Z Fold8 Ultra" && reconciled[0].isConnected && reconciled[0].endpoint == "192.168.50.46:42673" && reconciled[0].tailnetIP == "100.118.229.7")
        precondition(reconciled[1].displayName == "Pixel 6a" && reconciled[1].transport == .tailscale && reconciled[1].isKnown)
        precondition(reconciled[2].mdnsServiceName == "adb-R5CY74DR4DN-zZHLlm" && !reconciled[2].isKnown)

        // 3b. F1 regression: a different phone reusing a starred phone's endpoint must NOT inherit its ID or star.
        let reusedEndpoint = PairingEngine.reconcileDevices(
            rows: [],
            services: [
                .init(name: "adb-OTHER999-zzz", type: "_adb-tls-connect._tcp", endpoint: "192.168.50.46:42673", host: "192.168.50.46")
            ],
            tailnetPeers: [],
            knownDevices: [knownFold],
            verifiedIdentities: [:],
            busyStates: [:],
            companionStates: [:],
            rowErrors: [:]
        )
        precondition(reusedEndpoint.count == 1)
        precondition(reusedEndpoint[0].id != knownFold.id && !reusedEndpoint[0].autoConnect && !reusedEndpoint[0].isKnown, "Reused DHCP endpoint with different serial must not inherit star or identity")

        // 3c. F2 regression: two Tailscale peers with identical HostName stay separate and never share a star.
        let knownPixelOne = PairingEngine.KnownDevice(
            id: "tailnet:100.102.124.1",
            displayName: "Pixel 6a",
            model: "Pixel 6a",
            hardwareSerial: nil,
            mdnsServiceName: nil,
            tailnetIP: "100.102.124.1",
            tailnetName: "Pixel 6a",
            lastEndpoint: nil,
            autoConnect: true,
            lastConnectedAt: nil
        )
        let sameNamePeers = PairingEngine.reconcileDevices(
            rows: [],
            services: [],
            tailnetPeers: [
                .init(name: "Pixel 6a", address: "100.102.124.1"),
                .init(name: "Pixel 6a", address: "100.102.124.2")
            ],
            knownDevices: [knownPixelOne],
            verifiedIdentities: [:],
            busyStates: [:],
            companionStates: [:],
            rowErrors: [:]
        )
        precondition(sameNamePeers.count == 2, "Two Tailscale peers with the same display name must never collapse into one row")
        precondition(sameNamePeers.filter(\.autoConnect).count == 1, "Only the starred peer IP may inherit auto-connect")
        precondition(sameNamePeers.first { $0.tailnetIP == "100.102.124.2" }?.autoConnect == false)

        // 3d. F3 regression: LAN device must NOT retain saved tailnetIP when tailnetPeers is empty.
        let noTailnet = PairingEngine.reconcileDevices(
            rows: [],
            services: [
                .init(name: "adb-RFGL7122PBK-kMJolz", type: "_adb-tls-connect._tcp", endpoint: "192.168.50.46:42673", host: "192.168.50.46")
            ],
            tailnetPeers: [],
            knownDevices: [knownFold],
            verifiedIdentities: [:],
            busyStates: [:],
            companionStates: [:],
            rowErrors: [:]
        )
        precondition(noTailnet.count == 1 && noTailnet[0].tailnetIP == nil, "Offline/unavailable Tailscale IP must not be attached to LAN row")

        // 3e. F5 regression: USB-connected phone + available wireless mDNS service for same serial remain independent.
        let usbAndWifi = PairingEngine.reconcileDevices(
            rows: [
                PairingEngine.DeviceRow(
                    serial: "RFGL7122PBK",
                    state: "device",
                    model: "SM F976U",
                    product: nil,
                    device: nil,
                    transportID: "1",
                    isUSB: true
                )
            ],
            services: [
                .init(name: "adb-RFGL7122PBK-kMJolz", type: "_adb-tls-connect._tcp", endpoint: "192.168.50.46:42673", host: "192.168.50.46")
            ],
            tailnetPeers: [],
            knownDevices: [knownFold],
            verifiedIdentities: [
                "RFGL7122PBK": .init(displayName: "MONROE's Z Fold8 Ultra", model: "SM-F976U", hardwareSerial: "RFGL7122PBK")
            ],
            busyStates: [:],
            companionStates: [:],
            rowErrors: [:]
        )
        precondition(usbAndWifi.count == 2, "USB row must not absorb available wireless mDNS service")
        let usbRow = usbAndWifi.first { $0.transport == .usb }!
        let wifiRow = usbAndWifi.first { $0.transport == .wifi }!
        precondition(usbRow.isConnected && !usbRow.canDisconnect && !usbRow.canToggleAutoConnect)
        precondition(!wifiRow.isConnected && wifiRow.canToggleAutoConnect && wifiRow.autoConnect)

        // 3f. Round 3 F3 regression: merging previously USB-identified record + starred Tailscale record preserves the star and collapses duplicates.
        let usbKnown = PairingEngine.KnownDevice(
            id: "RFGL7122PBK",
            displayName: "MONROE's Z Fold8 Ultra",
            model: "SM-F976U",
            hardwareSerial: "RFGL7122PBK",
            mdnsServiceName: nil,
            tailnetIP: nil,
            tailnetName: nil,
            lastEndpoint: nil,
            autoConnect: false,
            lastConnectedAt: nil
        )
        let starredTailnetKnown = PairingEngine.KnownDevice(
            id: "tailnet:100.118.229.7",
            displayName: "MONROE's Z Fold8 Ultra",
            model: nil,
            hardwareSerial: nil,
            mdnsServiceName: nil,
            tailnetIP: "100.118.229.7",
            tailnetName: "MONROE's Z Fold8 Ultra",
            lastEndpoint: nil,
            autoConnect: true,
            lastConnectedAt: nil
        )
        let mergedKnown = PairingEngine.mergingKnownDevices(
            [usbKnown, starredTailnetKnown],
            id: "RFGL7122PBK",
            displayName: "MONROE's Z Fold8 Ultra",
            model: "SM-F976U",
            hardwareSerial: "RFGL7122PBK",
            mdnsServiceName: nil,
            tailnetIP: "100.118.229.7",
            tailnetName: "MONROE's Z Fold8 Ultra",
            lastEndpoint: "100.118.229.7:41234",
            autoConnectOverride: nil,
            connectedNow: true
        )
        precondition(mergedKnown.count == 1 && mergedKnown[0].id == "RFGL7122PBK" && mergedKnown[0].autoConnect && mergedKnown[0].tailnetIP == "100.118.229.7", "Merging USB and starred Tailscale records must preserve explicit star and deduplicate")

        // 3g. Round 3 F7 regression: offline mDNS transport with fresh matching mDNS service becomes reconnectable (.available).
        let offlineReconciled = PairingEngine.reconcileDevices(
            rows: [
                PairingEngine.DeviceRow(
                    serial: "adb-RFGL7122PBK-kMJolz._adb-tls-connect._tcp",
                    state: "offline",
                    model: "SM F976U",
                    product: nil,
                    device: nil,
                    transportID: "4",
                    isUSB: false
                )
            ],
            services: [
                .init(name: "adb-RFGL7122PBK-kMJolz", type: "_adb-tls-connect._tcp", endpoint: "192.168.50.46:49999", host: "192.168.50.46")
            ],
            tailnetPeers: [],
            knownDevices: [knownFold],
            verifiedIdentities: [:],
            busyStates: [:],
            companionStates: [:],
            rowErrors: [:]
        )
        precondition(offlineReconciled.count == 1 && offlineReconciled[0].state == .available && offlineReconciled[0].endpoint == "192.168.50.46:49999", "Fresh mDNS service must promote stale offline mDNS row to reconnectable")

        // 3h. Round 4 F8 + F9 regressions:
        // (a) Offline Tailscale row with live eligible peer promotes to .available.
        let offlineTailscale = PairingEngine.reconcileDevices(
            rows: [
                PairingEngine.DeviceRow(serial: "100.118.229.7:41234", state: "offline", model: "SM F976U", product: nil, device: nil, transportID: "5", isUSB: false)
            ],
            services: [],
            tailnetPeers: [.init(name: "MONROE's Z Fold8 Ultra", address: "100.118.229.7")],
            knownDevices: [knownFold],
            verifiedIdentities: [:],
            busyStates: [:],
            companionStates: [:],
            rowErrors: [:]
        )
        precondition(offlineTailscale.count == 1 && offlineTailscale[0].state == .available && offlineTailscale[0].transport == .tailscale, "Eligible live Tailscale peer must promote offline Tailscale row to .available")

        // (b) Connected Tailscale row must NOT have its active endpoint overwritten by a matching LAN mDNS service.
        let connectedTailscale = PairingEngine.reconcileDevices(
            rows: [
                PairingEngine.DeviceRow(serial: "100.118.229.7:41234", state: "device", model: "SM F976U", product: nil, device: nil, transportID: "6", isUSB: false)
            ],
            services: [
                .init(name: "adb-RFGL7122PBK-kMJolz", type: "_adb-tls-connect._tcp", endpoint: "192.168.50.46:42673", host: "192.168.50.46")
            ],
            tailnetPeers: [.init(name: "MONROE's Z Fold8 Ultra", address: "100.118.229.7")],
            knownDevices: [knownFold],
            verifiedIdentities: [
                "100.118.229.7:41234": .init(displayName: "MONROE's Z Fold8 Ultra", model: "SM-F976U", hardwareSerial: "RFGL7122PBK")
            ],
            busyStates: [:],
            companionStates: [:],
            rowErrors: [:]
        )
        precondition(connectedTailscale.count == 1 && connectedTailscale[0].transport == .tailscale && connectedTailscale[0].endpoint == "100.118.229.7:41234", "Connected Tailscale endpoint must not be overwritten by LAN mDNS discovery")

        // 3i. Round 5 F6 regression: endpoint-only offline row without stable identity must not expose auto-connect toggle.
        let endpointOnlyOffline = PairingEngine.reconcileDevices(
            rows: [
                PairingEngine.DeviceRow(serial: "192.168.1.99:44444", state: "offline", model: nil, product: nil, device: nil, transportID: "9", isUSB: false)
            ],
            services: [],
            tailnetPeers: [],
            knownDevices: [],
            verifiedIdentities: [:],
            busyStates: [:],
            companionStates: [:],
            rowErrors: [:]
        )
        precondition(endpointOnlyOffline.count == 1 && !endpointOnlyOffline[0].canToggleAutoConnect, "Endpoint-only offline row without stable identity must not offer auto-connect star")

        // Setup isolated temp directory for fake adb executable.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("connect-android-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fake = directory.appendingPathComponent("adb")
        let calls = directory.appendingPathComponent("calls")
        let envLog = directory.appendingPathComponent("env")

        func install(_ body: String) throws {
            try ("""
            #!/bin/sh
            printf '%s\\n' "$*" >> '\(calls.path)'
            printf '%s:ADB_MDNS_AUTO_CONNECT=%s\\n' "$1" "$ADB_MDNS_AUTO_CONNECT" >> '\(envLog.path)'
            """ + "\n" + body).write(to: fake, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fake.path)
            try? FileManager.default.removeItem(at: calls)
            try? FileManager.default.removeItem(at: envLog)
        }
        func history() -> String { (try? String(contentsOf: calls, encoding: .utf8)) ?? "" }
        func callLines() -> [String] { history().split(separator: "\n").map(String.init) }
        func wait(_ predicate: () -> Bool, seconds: Double = 8, line: Int = #line) async throws {
            let deadline = Date().addingTimeInterval(seconds)
            while !predicate() && Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
            if !predicate() {
                fputs("FAIL at line \(line)\nCalls:\n\(history())\n", stderr)
            }
            precondition(predicate(), "Timed out waiting for engine state at line \(line)")
        }
        func makeEngine() -> PairingEngine {
            let engine = PairingEngine(defaults: defaults)
            engine.tailnetEnabled = false
            engine.pollingEnabled = false
            engine.bonjourEnabled = false
            return engine
        }

        // 4. Existing verified connection preserves ADB server and populates friendly name.
        try install("""
        case "$*" in
          'devices -l') printf 'List of devices attached\\n192.168.1.2:38222 device model:SM_F976U\\n';;
          'mdns services') echo 'List of discovered mdns services';;
          '-s 192.168.1.2:38222 get-state') echo device;;
          '-s 192.168.1.2:38222 shell getprop ro.product.model') echo SM-F976U;;
          '-s 192.168.1.2:38222 shell settings get global device_name') echo "Monroe's Fold";;
          '-s 192.168.1.2:38222 shell getprop ro.serialno') echo RFGL7122PBK;;
          '-s 192.168.1.2:38222 shell pm list packages com.monroestone.connectandroid') echo '';;
          *) exit 7;;
        esac
        """)
        let existing = makeEngine()
        existing.start(adbURL: fake)
        try await wait { existing.connectedDevices.count == 1 }
        precondition(existing.connectedDevices[0].displayName == "Monroe's Fold")
        precondition(existing.connectedDevices[0].model == "SM-F976U")
        precondition(!history().contains("kill-server"), "Existing verified connection must preserve server")
        existing.stop()

        // 4b. F7 regression: empty first inventory followed by non-empty second inventory must preserve server.
        let secondCheckFile = directory.appendingPathComponent("second_check")
        try install("""
        case "$*" in
          'devices -l')
            if test -f '\(secondCheckFile.path)'; then
              printf 'List of devices attached\\nusb12345 device usb:1-1 model:Pixel_6a\\n'
            else
              touch '\(secondCheckFile.path)'
              echo 'List of devices attached'
            fi
            ;;
          'mdns services') echo 'List of discovered mdns services';;
          '-s usb12345 get-state') echo device;;
          '-s usb12345 shell getprop ro.product.model') echo Pixel 6a;;
          '-s usb12345 shell getprop ro.serialno') echo usb12345;;
          '-s usb12345 shell pm list packages com.monroestone.connectandroid') echo '';;
          *) exit 7;;
        esac
        """)
        let secondCheck = makeEngine()
        secondCheck.start(adbURL: fake)
        try await wait { secondCheck.connectedDevices.count == 1 }
        precondition(!history().contains("kill-server"), "Transport appearing on second inventory check must prevent server kill")
        secondCheck.stop()

        // 5. Unauthorized transport still protects server.
        try install("""
        case "$*" in
          'devices -l') printf 'List of devices attached\\nphone unauthorized\\n';;
          'mdns services') echo 'List of discovered mdns services';;
          *) exit 7;;
        esac
        """)
        let unauthorized = makeEngine()
        unauthorized.start(adbURL: fake)
        try await wait { !unauthorized.isPreparing && unauthorized.devices.count == 1 }
        precondition(!history().contains("kill-server"), "Unauthorized transport still protects server")
        precondition(unauthorized.devices[0].state == .unauthorized)
        unauthorized.stop()

        // 6. Multi-device LAN discovery, explicit connect/disconnect, companion re-check on refresh (F6), star-only launch auto-connect (F2/F4), and serial mismatch rejection (F1).
        defaults.removePersistentDomain(forName: suiteName)
        let stateFile = directory.appendingPathComponent("connected_list")
        try "".write(to: stateFile, atomically: true, encoding: .utf8)
        let companionInstalledFile = directory.appendingPathComponent("companion_installed")
        let grantFile = directory.appendingPathComponent("granted")
        let mdnsDelayFile = directory.appendingPathComponent("mdns_visible")
        try "1".write(to: mdnsDelayFile, atomically: true, encoding: .utf8)
        try install("""
        case "$*" in
          'devices -l')
            echo 'List of devices attached'
            cat '\(stateFile.path)'
            ;;
          'kill-server'|'start-server') exit 0;;
          'mdns services')
            echo 'List of discovered mdns services'
            if test -f '\(mdnsDelayFile.path)'; then
              echo 'adb-GINA111-abc _adb-tls-connect._tcp 192.168.1.55:41200'
              echo 'adb-FOLD222-xyz _adb-tls-connect._tcp 192.168.1.42:38222'
            fi
            ;;
          'connect 192.168.1.42:38222')
            grep -q '192.168.1.42:38222' '\(stateFile.path)' || echo '192.168.1.42:38222 device model:SM_F976U' >> '\(stateFile.path)'
            echo 'connected to 192.168.1.42:38222'
            ;;
          'connect 192.168.1.55:41200')
            grep -q '192.168.1.55:41200' '\(stateFile.path)' || echo '192.168.1.55:41200 device model:SM_F766U1' >> '\(stateFile.path)'
            echo 'connected to 192.168.1.55:41200'
            ;;
          'disconnect 192.168.1.55:41200')
            grep -v '192.168.1.55:41200' '\(stateFile.path)' > '\(stateFile.path).tmp' || true
            mv '\(stateFile.path).tmp' '\(stateFile.path)'
            echo 'disconnected 192.168.1.55:41200'
            ;;
          'disconnect 192.168.1.42:38222')
            grep -v '192.168.1.42:38222' '\(stateFile.path)' > '\(stateFile.path).tmp' || true
            mv '\(stateFile.path).tmp' '\(stateFile.path)'
            echo 'disconnected 192.168.1.42:38222'
            ;;
          '-s 192.168.1.42:38222 get-state') echo device;;
          '-s 192.168.1.42:38222 shell getprop ro.product.model') echo SM-F976U;;
          '-s 192.168.1.42:38222 shell settings get global device_name') echo "MONROE's Z Fold8 Ultra";;
          '-s 192.168.1.42:38222 shell getprop ro.serialno') echo FOLD222;;
          '-s 192.168.1.42:38222 shell pm list packages com.monroestone.connectandroid')
            if test -f '\(companionInstalledFile.path)'; then
              echo 'package:com.monroestone.connectandroid'
            else
              echo ''
            fi
            ;;
          '-s 192.168.1.42:38222 shell dumpsys package com.monroestone.connectandroid')
            if test -f '\(grantFile.path)'; then
              echo '  android.permission.WRITE_SECURE_SETTINGS: granted=true'
            else
              echo '  android.permission.WRITE_SECURE_SETTINGS: granted=false'
            fi
            ;;
          '-s 192.168.1.42:38222 shell pm grant com.monroestone.connectandroid android.permission.WRITE_SECURE_SETTINGS')
            touch '\(grantFile.path)'
            ;;
          '-s 192.168.1.55:41200 get-state') echo device;;
          '-s 192.168.1.55:41200 shell getprop ro.product.model') echo SM-F766U1;;
          '-s 192.168.1.55:41200 shell settings get global device_name') echo "Gina's Z Flip7";;
          '-s 192.168.1.55:41200 shell getprop ro.serialno') echo GINA111;;
          '-s 192.168.1.55:41200 shell pm list packages com.monroestone.connectandroid') echo '';;
          *) exit 9;;
        esac
        """)

        let picker = makeEngine()
        picker.start(adbURL: fake)
        try await wait { picker.refreshCount >= 1 && picker.availableDevices.count == 2 }
        precondition(picker.connectedDevices.isEmpty, "Unstarred LAN phones must never auto-connect")
        precondition(!callLines().contains { $0.hasPrefix("connect ") }, "No adb connect should run without user selection or star")
        precondition(history().components(separatedBy: "kill-server").count == 2, "Empty inventory refreshes exactly once")
        let startServerEnv = (try? String(contentsOf: envLog, encoding: .utf8)) ?? ""
        precondition(startServerEnv.contains("devices:ADB_MDNS_AUTO_CONNECT=0\n"), "Initial adb devices must set ADB_MDNS_AUTO_CONNECT=0")
        precondition(startServerEnv.contains("start-server:ADB_MDNS_AUTO_CONNECT=0\n"), "Fresh server must set ADB_MDNS_AUTO_CONNECT=0")

        // Connect Fold explicitly (companion initially NOT installed).
        let foldID = picker.availableDevices.first { $0.endpoint == "192.168.1.42:38222" }!.id
        picker.connect(deviceID: foldID)
        try await wait { picker.connectedDevices.count == 1 && picker.connectedDevices[0].companion == .notInstalled }
        precondition(picker.connectedDevices[0].displayName == "MONROE's Z Fold8 Ultra")
        precondition(picker.availableDevices.count == 1)

        // F6 regression: install companion while connected -> manual refresh re-checks and surfaces needsGrant -> grant succeeds.
        try "1".write(to: companionInstalledFile, atomically: true, encoding: .utf8)
        let beforeRefresh = picker.refreshCount
        picker.refresh()
        try await wait { picker.refreshCount > beforeRefresh && picker.connectedDevices[0].companion == .needsGrant }
        picker.allowPhoneControls(deviceID: picker.connectedDevices[0].id)
        try await wait { picker.connectedDevices[0].companion == .granted }

        // Connect second device simultaneously (multi-device!).
        let flipID = picker.availableDevices.first { $0.endpoint == "192.168.1.55:41200" }!.id
        picker.connect(deviceID: flipID)
        try await wait { picker.connectedDevices.count == 2 }

        // Disconnect ONLY Flip -> Fold remains connected.
        let connectedFlip = picker.connectedDevices.first { $0.endpoint == "192.168.1.55:41200" }!
        picker.disconnect(deviceID: connectedFlip.id)
        try await wait { picker.connectedDevices.count == 1 && picker.availableDevices.count == 1 }
        precondition(picker.connectedDevices[0].displayName == "MONROE's Z Fold8 Ultra")
        precondition(picker.availableDevices[0].displayName == "Gina's Z Flip7", "Known name persists after disconnect")
        precondition(callLines().contains("disconnect 192.168.1.55:41200"))

        // Star ONLY Fold, clear active transports, restart with delayed mDNS (F4 regression) -> Fold auto-connects when discovered within launch window, Flip stays available.
        picker.toggleAutoConnect(deviceID: picker.connectedDevices[0].id)
        picker.stop()

        try "".write(to: stateFile, atomically: true, encoding: .utf8)
        try? FileManager.default.removeItem(at: mdnsDelayFile)
        try? FileManager.default.removeItem(at: calls)
        let relaunched = makeEngine()
        relaunched.launchAutoConnectWindow = 5.0
        relaunched.start(adbURL: fake)
        try await wait { relaunched.refreshCount >= 1 }
        precondition(relaunched.connectedDevices.isEmpty && relaunched.availableDevices.isEmpty)
        // Simulate asynchronous discovery arriving shortly after launch.
        try "1".write(to: mdnsDelayFile, atomically: true, encoding: .utf8)
        let beforeDelayedRefresh = relaunched.refreshCount
        relaunched.refresh()
        try await wait { relaunched.refreshCount > beforeDelayedRefresh && relaunched.connectedDevices.count == 1 }
        precondition(relaunched.connectedDevices[0].displayName == "MONROE's Z Fold8 Ultra")
        precondition(relaunched.availableDevices.count == 1 && relaunched.availableDevices[0].displayName == "Gina's Z Flip7")
        precondition(!callLines().contains("connect 192.168.1.55:41200"), "Unstarred phone must never auto-connect on relaunch")

        // F2/F8 regression: disconnecting a starred device keeps it disconnected across observed refresh completions.
        try? FileManager.default.removeItem(at: calls)
        relaunched.disconnect(deviceID: relaunched.connectedDevices[0].id)
        try await wait { relaunched.connectedDevices.isEmpty && relaunched.availableDevices.count == 2 }
        let beforeDisconnectCheck = relaunched.refreshCount
        relaunched.refresh()
        try await wait { relaunched.refreshCount > beforeDisconnectCheck }
        precondition(relaunched.connectedDevices.isEmpty, "Disconnecting a starred device must keep it disconnected")
        precondition(!callLines().contains("connect 192.168.1.42:38222"), "Refresh must not reconnect a disconnected starred device")

        // Starring an available device mid-session only takes effect on next launch, not immediately.
        let availableFlipID = relaunched.availableDevices.first { $0.endpoint == "192.168.1.55:41200" }!.id
        relaunched.toggleAutoConnect(deviceID: availableFlipID)
        let beforeStarCheck = relaunched.refreshCount
        relaunched.refresh()
        try await wait { relaunched.refreshCount > beforeStarCheck }
        precondition(relaunched.connectedDevices.isEmpty && !callLines().contains("connect 192.168.1.55:41200"), "Starring an available device must not connect immediately")
        relaunched.stop()

        // 6b. F1 + F6/F8 regression: dual wireless transports (mDNS + ip:port) + USB on one phone disconnects BOTH wireless serials while preserving USB.
        let dualState = directory.appendingPathComponent("dual_state")
        try """
        adb-FOLD222-xyz._adb-tls-connect._tcp device model:SM_F976U
        192.168.1.42:38222 device model:SM_F976U
        FOLD222 device usb:1-1 model:SM_F976U
        """.write(to: dualState, atomically: true, encoding: .utf8)
        try install("""
        case "$*" in
          'devices -l')
            echo 'List of devices attached'
            cat '\(dualState.path)'
            ;;
          'mdns services')
            echo 'List of discovered mdns services'
            echo 'adb-FOLD222-xyz _adb-tls-connect._tcp 192.168.1.42:38222'
            ;;
          'disconnect adb-FOLD222-xyz._adb-tls-connect._tcp')
            grep -v 'adb-FOLD222-xyz._adb-tls-connect._tcp' '\(dualState.path)' > '\(dualState.path).tmp' || true
            mv '\(dualState.path).tmp' '\(dualState.path)'
            ;;
          'disconnect 192.168.1.42:38222')
            grep -v '192.168.1.42:38222' '\(dualState.path)' > '\(dualState.path).tmp' || true
            mv '\(dualState.path).tmp' '\(dualState.path)'
            ;;
          '-s '*get-state) echo device;;
          '-s '*'shell getprop ro.product.model') echo SM-F976U;;
          '-s '*'shell settings get global device_name') echo "MONROE's Z Fold8 Ultra";;
          '-s '*'shell getprop ro.serialno') echo FOLD222;;
          '-s '*'shell pm list packages com.monroestone.connectandroid') echo '';;
          *) exit 9;;
        esac
        """)
        let dual = makeEngine()
        dual.start(adbURL: fake)
        try await wait { dual.refreshCount >= 1 && dual.connectedDevices.count == 2 }
        let wirelessFold = dual.connectedDevices.first { $0.transport == .wifi }!
        precondition(wirelessFold.wirelessSerials.count == 2, "Both wireless serials must be tracked on the merged wireless row")
        dual.disconnect(deviceID: wirelessFold.id)
        try await wait { dual.connectedDevices.count == 1 && dual.availableDevices.count == 1 }
        precondition(dual.connectedDevices[0].transport == .usb, "USB transport must remain connected after wireless disconnect")
        precondition(callLines().contains("disconnect adb-FOLD222-xyz._adb-tls-connect._tcp"))
        precondition(callLines().contains("disconnect 192.168.1.42:38222"))
        dual.stop()

        // 6c. F1 regression: connecting to an endpoint where a different hardware serial answers must be rejected and disconnected.
        try install("""
        case "$*" in
          'devices -l') echo 'List of devices attached';;
          'kill-server'|'start-server') exit 0;;
          'mdns services')
            echo 'List of discovered mdns services'
            echo 'adb-FOLD222-xyz _adb-tls-connect._tcp 192.168.1.42:38222'
            ;;
          'connect 192.168.1.42:38222') echo 'connected to 192.168.1.42:38222';;
          'disconnect 192.168.1.42:38222') echo 'disconnected';;
          '-s 192.168.1.42:38222 get-state') echo device;;
          '-s 192.168.1.42:38222 shell getprop ro.product.model') echo WrongModel;;
          '-s 192.168.1.42:38222 shell getprop ro.serialno') echo WRONG999;;
          *) exit 9;;
        esac
        """)
        let mismatch = makeEngine()
        mismatch.start(adbURL: fake)
        try await wait { mismatch.refreshCount >= 1 && mismatch.availableDevices.count == 1 }
        // Wait for auto-connect (or trigger explicitly) to hit the serial mismatch and reject.
        if mismatch.availableDevices[0].errorMessage == nil && !mismatch.availableDevices[0].isBusy {
            mismatch.connect(deviceID: mismatch.availableDevices[0].id)
        }
        try await wait { mismatch.availableDevices.first?.errorMessage != nil }
        precondition(mismatch.connectedDevices.isEmpty, "Hardware serial mismatch must never report connected")
        precondition(callLines().contains("disconnect 192.168.1.42:38222"), "Mismatched endpoint must be disconnected")
        mismatch.stop()

        // 6d. Round 3 F1 regression: replacing same IP:port with a new transport_id invalidates cached identity and revalidates.
        let tidFile = directory.appendingPathComponent("tid_phase")
        try "1".write(to: tidFile, atomically: true, encoding: .utf8)
        try install("""
        phase=$(cat '\(tidFile.path)')
        case "$*" in
          'devices -l')
            if [ "$phase" = "1" ]; then
              printf 'List of devices attached\\n192.168.1.88:40000 device model:PhoneOne transport_id:10\\n'
            else
              printf 'List of devices attached\\n192.168.1.88:40000 device model:PhoneTwo transport_id:11\\n'
            fi
            ;;
          'mdns services') echo 'List of discovered mdns services';;
          '-s 192.168.1.88:40000 get-state'|'-t 10 get-state'|'-t 11 get-state') echo device;;
          '-s 192.168.1.88:40000 shell getprop ro.product.model'|'-t 10 shell getprop ro.product.model'|'-t 11 shell getprop ro.product.model')
            if [ "$phase" = "1" ]; then echo PhoneOne; else echo PhoneTwo; fi;;
          '-s 192.168.1.88:40000 shell settings get global device_name'|'-t 10 shell settings get global device_name'|'-t 11 shell settings get global device_name')
            if [ "$phase" = "1" ]; then echo "Phone One"; else echo "Phone Two"; fi;;
          '-s 192.168.1.88:40000 shell getprop ro.serialno'|'-t 10 shell getprop ro.serialno'|'-t 11 shell getprop ro.serialno')
            if [ "$phase" = "1" ]; then echo SER1; else echo SER2; fi;;
          '-s 192.168.1.88:40000 shell pm list packages com.monroestone.connectandroid'|'-t 10 shell pm list packages com.monroestone.connectandroid'|'-t 11 shell pm list packages com.monroestone.connectandroid') echo '';;
          *) exit 9;;
        esac
        """)
        let tidEngine = makeEngine()
        tidEngine.start(adbURL: fake)
        try await wait { tidEngine.refreshCount >= 1 && tidEngine.connectedDevices.first?.displayName == "Phone One" }
        try "2".write(to: tidFile, atomically: true, encoding: .utf8)
        let beforeTidRefresh = tidEngine.refreshCount
        tidEngine.refresh()
        try await wait { tidEngine.refreshCount > beforeTidRefresh && tidEngine.connectedDevices.first?.displayName == "Phone Two" }
        precondition(tidEngine.connectedDevices[0].hardwareSerial == "SER2", "New transport_id must invalidate cached identity and revalidate")
        tidEngine.stop()

        // 6e. Round 3 F6 regression: USB + Wi-Fi for the same phone sync companion grant across both rows, and explicit refresh detects revocation.
        let syncGrantFile = directory.appendingPathComponent("sync_granted")
        try install("""
        case "$*" in
          'devices -l')
            printf 'List of devices attached\\n192.168.1.42:38222 device model:SM_F976U transport_id:20\\nFOLD222 device usb:1-1 model:SM_F976U transport_id:21\\n'
            ;;
          'mdns services') echo 'List of discovered mdns services';;
          '-s '*get-state|'-t '*get-state) echo device;;
          '-s '*'shell getprop ro.product.model'|'-t '*'shell getprop ro.product.model') echo SM-F976U;;
          '-s '*'shell settings get global device_name'|'-t '*'shell settings get global device_name') echo "MONROE's Z Fold8 Ultra";;
          '-s '*'shell getprop ro.serialno'|'-t '*'shell getprop ro.serialno') echo FOLD222;;
          '-s '*'shell pm list packages com.monroestone.connectandroid'|'-t '*'shell pm list packages com.monroestone.connectandroid') echo 'package:com.monroestone.connectandroid';;
          '-s '*'shell dumpsys package com.monroestone.connectandroid'|'-t '*'shell dumpsys package com.monroestone.connectandroid')
            if test -f '\(syncGrantFile.path)'; then
              echo '  android.permission.WRITE_SECURE_SETTINGS: granted=true'
            else
              echo '  android.permission.WRITE_SECURE_SETTINGS: granted=false'
            fi
            ;;
          '-t 20 shell pm grant com.monroestone.connectandroid android.permission.WRITE_SECURE_SETTINGS')
            touch '\(syncGrantFile.path)'
            ;;
          *) exit 9;;
        esac
        """)
        let syncEngine = makeEngine()
        syncEngine.start(adbURL: fake)
        try await wait { syncEngine.connectedDevices.count == 2 && syncEngine.connectedDevices.allSatisfy { $0.companion == .needsGrant } }
        let wifiRowID = syncEngine.connectedDevices.first { $0.transport == .wifi }!.id
        syncEngine.allowPhoneControls(deviceID: wifiRowID)
        try await wait { syncEngine.connectedDevices.allSatisfy { $0.companion == .granted } }
        precondition(callLines().contains("-t 20 shell pm grant com.monroestone.connectandroid android.permission.WRITE_SECURE_SETTINGS"), "Privilege grant must target verified transport_id via -t")
        // Revoke permission externally -> explicit refresh must detect revocation on both rows.
        try? FileManager.default.removeItem(at: syncGrantFile)
        let beforeRevokeRefresh = syncEngine.refreshCount
        syncEngine.refresh()
        try await wait { syncEngine.refreshCount > beforeRevokeRefresh && syncEngine.connectedDevices.allSatisfy { $0.companion == .needsGrant } }
        syncEngine.stop()

        // 6f. Round 4 F3 regression: "already connected" mismatch must NOT disconnect pre-existing transport.
        try install("""
        case "$*" in
          'devices -l') printf 'List of devices attached\\n192.168.1.42:38222 device model:WrongModel transport_id:30\\n';;
          'mdns services')
            echo 'List of discovered mdns services'
            echo 'adb-FOLD222-xyz _adb-tls-connect._tcp 192.168.1.42:38222'
            ;;
          'connect 192.168.1.42:38222') echo 'already connected to 192.168.1.42:38222';;
          'disconnect 192.168.1.42:38222') echo 'should not disconnect';;
          '-t 30 get-state'|'-s 192.168.1.42:38222 get-state') echo device;;
          '-t 30 shell getprop ro.product.model'|'-s 192.168.1.42:38222 shell getprop ro.product.model') echo WrongModel;;
          '-t 30 shell getprop ro.serialno'|'-s 192.168.1.42:38222 shell getprop ro.serialno') echo WRONG999;;
          '-t 30 shell pm list packages com.monroestone.connectandroid') echo '';;
          *) exit 9;;
        esac
        """)
        let preserveExisting = makeEngine()
        preserveExisting.start(adbURL: fake)
        try await wait { preserveExisting.refreshCount >= 1 && preserveExisting.availableDevices.count == 1 }
        if preserveExisting.availableDevices[0].errorMessage == nil && !preserveExisting.availableDevices[0].isBusy {
            preserveExisting.connect(deviceID: preserveExisting.availableDevices[0].id)
        }
        try await wait { preserveExisting.availableDevices.first?.errorMessage != nil }
        precondition(!callLines().contains("disconnect 192.168.1.42:38222"), "Mismatch cleanup must never disconnect a pre-existing transport")
        preserveExisting.stop()

        // 6g. Round 5 F1 regression: missing ro.serialno must NOT satisfy an expected hardware serial.
        try install("""
        case "$*" in
          'devices -l') echo 'List of devices attached';;
          'kill-server'|'start-server') exit 0;;
          'mdns services')
            echo 'List of discovered mdns services'
            echo 'adb-FOLD222-xyz _adb-tls-connect._tcp 192.168.1.42:38222'
            ;;
          'connect 192.168.1.42:38222') echo 'connected to 192.168.1.42:38222';;
          'disconnect 192.168.1.42:38222') echo 'disconnected';;
          '-s 192.168.1.42:38222 get-state') echo device;;
          '-s 192.168.1.42:38222 shell getprop ro.product.model') echo MissingSerialPhone;;
          '-s 192.168.1.42:38222 shell getprop ro.serialno') echo '';;
          *) exit 9;;
        esac
        """)
        let missingSerial = makeEngine()
        missingSerial.start(adbURL: fake)
        try await wait { missingSerial.refreshCount >= 1 && missingSerial.availableDevices.count == 1 }
        if missingSerial.availableDevices[0].errorMessage == nil && !missingSerial.availableDevices[0].isBusy {
            missingSerial.connect(deviceID: missingSerial.availableDevices[0].id)
        }
        try await wait { missingSerial.availableDevices.first?.errorMessage != nil }
        precondition(missingSerial.connectedDevices.isEmpty, "Missing ro.serialno must never match an expected hardware serial")
        precondition(callLines().contains("disconnect 192.168.1.42:38222"))
        missingSerial.stop()

        // 6h. Round 5 F2 regression: replacing a connected transport_id immediately before Disconnect must NOT disconnect the replacement phone.
        let replaceBeforeDisconnectFile = directory.appendingPathComponent("replace_before_disc")
        try "1".write(to: replaceBeforeDisconnectFile, atomically: true, encoding: .utf8)
        try install("""
        phase=$(cat '\(replaceBeforeDisconnectFile.path)')
        case "$*" in
          'devices -l')
            if [ "$phase" = "1" ]; then
              printf 'List of devices attached\\n192.168.1.77:40000 device model:PhoneOne transport_id:40\\n'
            else
              printf 'List of devices attached\\n192.168.1.77:40000 device model:PhoneTwo transport_id:41\\n'
            fi
            ;;
          'mdns services') echo 'List of discovered mdns services';;
          'disconnect 192.168.1.77:40000') echo 'should not disconnect replacement';;
          '-t 40 get-state'|'-t 41 get-state') echo device;;
          '-t 40 shell getprop ro.product.model') echo PhoneOne;;
          '-t 40 shell getprop ro.serialno') echo SER1;;
          '-t 41 shell getprop ro.product.model') echo PhoneTwo;;
          '-t 41 shell getprop ro.serialno') echo SER2;;
          '-t 40 shell pm list packages com.monroestone.connectandroid'|'-t 41 shell pm list packages com.monroestone.connectandroid') echo '';;
          *) exit 9;;
        esac
        """)
        let disconnectGuard = makeEngine()
        disconnectGuard.start(adbURL: fake)
        try await wait { disconnectGuard.refreshCount >= 1 && disconnectGuard.connectedDevices.first?.hardwareSerial == "SER1" }
        let phoneOneID = disconnectGuard.connectedDevices[0].id
        // Swap transport_id right before clicking Disconnect on Phone One.
        try "2".write(to: replaceBeforeDisconnectFile, atomically: true, encoding: .utf8)
        disconnectGuard.disconnect(deviceID: phoneOneID)
        try await wait { disconnectGuard.connectedDevices.first?.hardwareSerial == "SER2" }
        precondition(!callLines().contains("disconnect 192.168.1.77:40000"), "Disconnect must never kill a replacement phone whose transport_id changed")
        disconnectGuard.stop()

        // 7. QR pairing while another device is ALREADY connected (secret redacted, separate ports, preserves existing connection, opt-in auto-connect stays false).
        defaults.removePersistentDomain(forName: suiteName)
        let qrDevicesFile = directory.appendingPathComponent("qr_devices")
        try "192.168.1.10:35555 device model:ExistingPhone\n".write(to: qrDevicesFile, atomically: true, encoding: .utf8)
        let nameFile = directory.appendingPathComponent("service")
        try install("""
        case "$*" in
          'devices -l')
            echo 'List of devices attached'
            cat '\(qrDevicesFile.path)'
            ;;
          'mdns services')
            echo 'List of discovered mdns services'
            if test -f '\(nameFile.path)'; then
              name=$(cat '\(nameFile.path)')
              printf '%s _adb-tls-pairing._tcp 192.168.1.2:37111\\n' "$name"
              echo 'studio-wrong _adb-tls-pairing._tcp 192.168.1.3:39999'
              echo 'adb-OLD000-zzz _adb-tls-connect._tcp 192.168.1.2:38111'
              echo 'adb-NEW999-abc _adb-tls-connect._tcp 192.168.1.2:38222'
            fi
            ;;
          'pair 192.168.1.2:37111')
            read secret
            echo 'Successfully paired to 192.168.1.2:37111 [guid=adb-NEW999-abc]'
            ;;
          'connect 192.168.1.2:38222')
            echo '192.168.1.2:38222 device model:FreshPhone' >> '\(qrDevicesFile.path)'
            echo 'connected to 192.168.1.2:38222'
            ;;
          '-s 192.168.1.10:35555 get-state') echo device;;
          '-s 192.168.1.10:35555 shell getprop ro.product.model') echo ExistingPhone;;
          '-s 192.168.1.10:35555 shell getprop ro.serialno') echo EXIST111;;
          '-s 192.168.1.10:35555 shell pm list packages com.monroestone.connectandroid') echo '';;
          '-s 192.168.1.2:38222 get-state') echo device;;
          '-s 192.168.1.2:38222 shell getprop ro.product.model') echo FreshPhone;;
          '-s 192.168.1.2:38222 shell settings get global device_name') echo "Fresh Phone";;
          '-s 192.168.1.2:38222 shell getprop ro.serialno') echo NEW999;;
          '-s 192.168.1.2:38222 shell pm list packages com.monroestone.connectandroid') echo '';;
          *) exit 9;;
        esac
        """)
        let qrEngine = makeEngine()
        qrEngine.start(adbURL: fake)
        try await wait { qrEngine.connectedDevices.count == 1 }
        qrEngine.startQRPairing()
        try await wait { qrEngine.pairingPhase == .scanning && qrEngine.qrPayload != nil }
        let payload = qrEngine.qrPayload!
        precondition(payload.hasPrefix("WIFI:T:ADB;S:studio-"))
        let password = payload.components(separatedBy: "P:")[1].components(separatedBy: ";")[0]
        precondition(!qrEngine.log.contains(password), "QR secret must never enter log")
        let selectedName = payload.components(separatedBy: "S:")[1].components(separatedBy: ";")[0]
        try selectedName.write(to: nameFile, atomically: true, encoding: .utf8)
        try await wait { qrEngine.pairingPhase == .succeeded && qrEngine.connectedDevices.count == 2 }
        precondition(!qrEngine.log.contains(password), "QR secret must remain excluded from log")
        precondition(callLines().contains("pair 192.168.1.2:37111"))
        precondition(callLines().contains("connect 192.168.1.2:38222"))
        precondition(!callLines().contains("connect 192.168.1.2:38111"), "Competing same-host service with different GUID must never be connected")
        precondition(!history().contains("39999"), "Unrelated pairing services must not be selected")
        precondition(!history().contains("kill-server"), "QR pairing while connected must preserve server")
        let pairedPhone = qrEngine.connectedDevices.first { $0.endpoint == "192.168.1.2:38222" }!
        precondition(!pairedPhone.autoConnect, "QR pairing must not implicitly star auto-connect (opt-in only)")
        qrEngine.stop()

        // 8. Failed inventory must never imply empty inventory.
        try install("exit 1\n")
        let failed = makeEngine()
        failed.start(adbURL: fake)
        try await wait { failed.adbError != nil }
        precondition(!history().contains("kill-server"), "Failed inventory must never imply empty inventory")
        failed.stop()

        // 9. Hanging child cancellation kills only child, never server.
        let pidFile = directory.appendingPathComponent("pid")
        try install("echo $$ > '\(pidFile.path)'\nexec /bin/sleep 30\n")
        let hanging = makeEngine()
        hanging.start(adbURL: fake)
        try await wait { FileManager.default.fileExists(atPath: pidFile.path) }
        let pid = Int32(try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines))!
        hanging.stop()
        try await wait { kill(pid, 0) != 0 }
        precondition(!history().contains("kill-server"), "Cancelling an inventory child must not stop the shared server")

        // 10. Companion detection and grant parsing.
        precondition(PairingEngine.listsPackage("package:com.monroestone.connectandroid\n", PairingEngine.companionPackage))
        precondition(!PairingEngine.listsPackage("package:com.monroestone.connectandroid.debug\n", PairingEngine.companionPackage))
        precondition(PairingEngine.hasSecureSettingsGrant("  android.permission.WRITE_SECURE_SETTINGS: granted=true\n"))
        precondition(!PairingEngine.hasSecureSettingsGrant("  android.permission.WRITE_SECURE_SETTINGS: granted=false\n"))

        // 11. Tailnet peers: only my own online Android devices, IPv4 address.
        let status = #"{"Self":{"UserID":1},"Peer":{"a":{"HostName":"fold","OS":"android","Online":true,"UserID":1,"TailscaleIPs":["100.118.229.7","fd7a::1"]},"b":{"HostName":"friend","OS":"android","Online":true,"UserID":2,"TailscaleIPs":["100.67.0.1"]},"c":{"HostName":"pixel","OS":"android","Online":false,"UserID":1,"TailscaleIPs":["100.102.0.1"]},"d":{"HostName":"server","OS":"linux","Online":true,"UserID":1,"TailscaleIPs":["100.108.0.1"]}}}"#
        precondition(PairingEngine.ownAndroidPeers(fromTailscaleStatus: Data(status.utf8)) == [.init(name: "fold", address: "100.118.229.7")])
        precondition(PairingEngine.ownAndroidPeers(fromTailscaleStatus: Data("not json".utf8)).isEmpty)

        // 12. Port scan finds a real local listener and nothing else in a small range.
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        var bound = sockaddr_in(); bound.sin_family = sa_family_t(AF_INET); bound.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        bound.sin_addr.s_addr = inet_addr("127.0.0.1"); bound.sin_port = 0
        _ = withUnsafePointer(to: &bound) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        listen(listener, 8)
        var actual = sockaddr_in(); var actualLength = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actual) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener, $0, &actualLength) } }
        let listening = UInt16(bigEndian: actual.sin_port)
        let low = listening > 200 ? listening - 100 : 1
        let scanned = await PairingEngine.openPorts(host: "127.0.0.1", ports: low...(low + 200))
        precondition(scanned.contains(listening), "Scanner must find the open port")
        close(listener)

        // 13. Agent bridge helpers, unusable-device reasons, and automation result files.
        let bridgeDir = FileManager.default.temporaryDirectory.appendingPathComponent("connect-android-bridge-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: bridgeDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: bridgeDir) }
        let bridgeADB = bridgeDir.appendingPathComponent("adb")
        let bridgeLog = bridgeDir.appendingPathComponent("history")
        func installBridgeADB(_ body: String) throws {
            try "".write(to: bridgeLog, atomically: true, encoding: .utf8)
            let script = "#!/bin/sh\necho \"$*\" >> '\(bridgeLog.path)'\n" + body + "\n"
            try script.write(to: bridgeADB, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bridgeADB.path)
        }
        func bridgeHistory() -> String { (try? String(contentsOf: bridgeLog, encoding: .utf8)) ?? "" }
        func waitFor(_ predicate: @MainActor () -> Bool) async throws {
            for _ in 0..<200 {
                if predicate() { return }
                try await Task.sleep(nanoseconds: 25_000_000)
            }
            fatalError("Timed out waiting for expected state")
        }
        func readResult(_ url: URL) -> [String: Any]? {
            guard let data = try? Data(contentsOf: url) else { return nil }
            return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        }

        precondition(PairingEngine.transport(of: "R5CX123ABC") == "usb")
        precondition(PairingEngine.transport(of: "emulator-5554") == "emulator")
        precondition(PairingEngine.transport(of: "192.168.1.2:38222") == "wifi")
        precondition(PairingEngine.matchesPairedDevice("adb-R5CX123-abc._adb-tls-connect._tcp", host: "192.168.1.9", guid: "adb-R5CX123"))
        precondition(PairingEngine.matchesPairedDevice("[fe80::1]:38222", host: "fe80::1", guid: nil))
        precondition(!PairingEngine.matchesPairedDevice("192.168.1.8:38222", host: "192.168.1.9", guid: nil))

        let bridgeDefaultsSuite = "connect-android-bridge-tests-" + UUID().uuidString
        let bridgeDefaults = UserDefaults(suiteName: bridgeDefaultsSuite)!
        bridgeDefaults.removePersistentDomain(forName: bridgeDefaultsSuite)
        defer { bridgeDefaults.removePersistentDomain(forName: bridgeDefaultsSuite) }
        bridgeDefaults.set(bridgeADB.path, forKey: PairingEngine.selectedADBPathKey)
        try installBridgeADB("echo ok")
        precondition(PairingEngine.resolveADB(explicit: nil, defaults: bridgeDefaults) == bridgeADB.path)

        // Details records plain reasons for unusable transports, and result file writes ready (owner-only).
        try installBridgeADB("""
        case "$*" in
          'devices -l') printf 'List of devices attached\\nR5CX123ABC unauthorized\\nemulator-5554 device\\nstale:5555 offline\\n';;
          'mdns services') echo 'List of discovered mdns services';;
          '-s emulator-5554 get-state') exit 1;;
          *) exit 7;;
        esac
        """)
        let resultCancel = bridgeDir.appendingPathComponent("result-cancel.json")
        let explained = PairingEngine(defaults: bridgeDefaults, resultURL: resultCancel)
        explained.tailnetEnabled = false
        explained.pollingEnabled = false
        explained.bonjourEnabled = false
        explained.start(adbURL: bridgeADB)
        try await waitFor { explained.refreshCount >= 1 }
        precondition(explained.log.contains("R5CX123ABC is listed but not usable: this Mac is not authorized"))
        precondition(explained.log.contains("stale:5555 is listed but not usable: the phone is not responding"))
        precondition(explained.log.contains("emulator-5554 is listed but not usable: ADB lists it as ready, but it did not answer"))
        precondition(readResult(resultCancel)?["state"] as? String == "pending")
        let perms = (try FileManager.default.attributesOfItem(atPath: resultCancel.path)[.posixPermissions] as? NSNumber)?.intValue
        precondition(perms == 0o600, "Result file must be owner-only")
        explained.stop()
        precondition(readResult(resultCancel)?["state"] as? String == "cancelled")
        precondition(!bridgeHistory().contains("kill-server"))

        // Already-connected emulator writes ready to --result-file without disturbing transports.
        try installBridgeADB("""
        case "$*" in
          'devices -l') printf 'List of devices attached\\nemulator-5554 device\\n';;
          'mdns services') echo 'List of discovered mdns services';;
          '-s emulator-5554 get-state') echo device;;
          '-s emulator-5554 shell getprop ro.product.model') echo EmulatorPhone;;
          '-s emulator-5554 shell settings get global device_name') echo TestEmu;;
          '-s emulator-5554 shell getprop ro.serialno') echo EMUSERIAL;;
          *) exit 7;;
        esac
        """)
        let resultReady = bridgeDir.appendingPathComponent("result-ready.json")
        let emuEngine = PairingEngine(defaults: bridgeDefaults, resultURL: resultReady)
        emuEngine.tailnetEnabled = false
        emuEngine.pollingEnabled = false
        emuEngine.bonjourEnabled = false
        emuEngine.start(adbURL: bridgeADB)
        try await waitFor { readResult(resultReady)?["state"] as? String == "ready" }
        precondition(readResult(resultReady)?["device"] as? String == "EmulatorPhone")
        precondition(readResult(resultReady)?["serial"] as? String == "emulator-5554")
        precondition(!bridgeHistory().contains("kill-server"))
        emuEngine.stop()
        precondition(readResult(resultReady)?["state"] as? String == "ready", "stop() after ready must not overwrite with cancelled")

        // Failing ADB inventory writes failed to --result-file without touching the real ADB server.
        try installBridgeADB("echo 'adb failed' >&2; exit 2")
        let resultFail = bridgeDir.appendingPathComponent("result-fail.json")
        let failEngine = PairingEngine(defaults: bridgeDefaults, resultURL: resultFail)
        failEngine.tailnetEnabled = false
        failEngine.pollingEnabled = false
        failEngine.bonjourEnabled = false
        failEngine.start(adbURL: bridgeADB)
        try await waitFor { readResult(resultFail)?["state"] as? String == "failed" }
        precondition((readResult(resultFail)?["message"] as? String)?.isEmpty == false)
        failEngine.stop()

        // 14. --status inventory and MCP tools.
        let pngBytes = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==")!
        let screenPNG = bridgeDir.appendingPathComponent("screen.png")
        try pngBytes.write(to: screenPNG)
        let mixedInventory = """
        case "$*" in
          'devices -l') printf 'List of devices attached\\n192.168.1.2:38222 device\\nR5CX123ABC unauthorized\\nemulator-5554 device\\nstale:5555 offline\\n';;
          'mdns services') echo 'List of discovered mdns services';;
          '-s 192.168.1.2:38222 get-state') echo device;;
          '-s 192.168.1.2:38222 shell getprop ro.product.model') echo BridgePhone;;
          '-s 192.168.1.2:38222 shell echo hi') echo hi;;
          '-s 192.168.1.2:38222 shell false') exit 1;;
          '-s 192.168.1.2:38222 install -r \(bridgeADB.path)') echo Success;;
          '-s 192.168.1.2:38222 exec-out screencap -p') cat '\(screenPNG.path)';;
          'connect 10.0.0.9:5555') echo 'failed to connect';;
          'connect 10.0.0.8:5555') echo "failed to connect to '10.0.0.8:5555': No route to host";;
          *) exit 7;;
        esac
        """
        try installBridgeADB(mixedInventory)
        var bridge = AgentBridge(adbOverride: bridgeADB.path, defaults: bridgeDefaults)
        bridge.discover = { [] }
        let bridgeStatus = try await bridge.status()
        precondition(bridgeStatus.ready && bridgeStatus.devices.count == 4)
        precondition(bridgeStatus.devices[0].usable && bridgeStatus.devices[0].model == "BridgePhone" && bridgeStatus.devices[0].transport == "wifi")
        precondition(!bridgeStatus.devices[1].usable && bridgeStatus.devices[1].reason?.contains("not authorized") == true && bridgeStatus.devices[1].transport == "usb")
        precondition(!bridgeStatus.devices[2].usable && bridgeStatus.devices[2].reason?.contains("did not answer") == true && bridgeStatus.devices[2].transport == "emulator")
        precondition(!bridgeStatus.devices[3].usable && bridgeStatus.devices[3].state == "offline")
        precondition(AgentBridge.json(bridgeStatus).contains("\"serial\" : \"192.168.1.2:38222\""))

        func check(_ passed: Bool, _ why: String = "", line: UInt = #line) { precondition(passed, "line \(line) \(why)") }
        func rpc(_ method: String, _ params: [String: Any] = [:], id: Any? = 1) async -> [String: Any]? {
            var message: [String: Any] = ["jsonrpc": "2.0", "method": method, "params": params]
            if let id { message["id"] = id }
            return await bridge.handle(message)
        }
        func tool(_ name: String, _ arguments: [String: Any] = [:]) async -> (text: String, isError: Bool, content: [[String: Any]]) {
            let result = await rpc("tools/call", ["name": name, "arguments": arguments])?["result"] as? [String: Any] ?? [:]
            let content = result["content"] as? [[String: Any]] ?? []
            let text = content.compactMap { $0["text"] as? String }.joined()
            return (text, result["isError"] as? Bool ?? true, content)
        }

        let hello = await rpc("initialize", ["protocolVersion": "2025-03-26"])?["result"] as? [String: Any]
        precondition(hello?["protocolVersion"] as? String == "2025-03-26")
        check(await rpc("notifications/initialized", id: nil) == nil, "Notifications get no reply")
        let listed = (await rpc("tools/list")?["result"] as? [String: Any])?["tools"] as? [[String: Any]] ?? []
        precondition(listed.compactMap { $0["name"] as? String } == ["status", "connect", "adb", "install", "screenshot"])
        check((await rpc("nope")?["error"] as? [String: Any])?["code"] as? Int == -32601)
        check(await tool("status").text.contains("BridgePhone"))
        check(await tool("connect").text.contains("192.168.1.2:38222"), "connect reuses a device that already answers")
        let echoed = await tool("adb", ["args": ["shell", "echo", "hi"]])
        precondition(echoed.text == "hi\n" && !echoed.isError)
        precondition(bridgeHistory().contains("-s 192.168.1.2:38222 shell echo hi"), "The single usable device is addressed by serial")
        check(await tool("adb", ["args": ["shell", "false"]]).isError)
        for refused in ["kill-server", "pair", "disconnect", "tcpip", "usb", "reconnect"] {
            check(await tool("adb", ["args": [refused]]).isError)
        }
        check(await tool("adb", ["args": ["-s", "x", "kill-server"]]).isError)
        check(await tool("adb", ["args": ["shell"]]).isError, "No interactive shell")
        precondition(!bridgeHistory().contains("kill-server") && !bridgeHistory().contains("pair") && !bridgeHistory().contains("disconnect"))
        check(await tool("install", ["path": bridgeADB.path]).text.hasPrefix("Installed adb on 192.168.1.2:38222"))
        check(await tool("install", ["path": "relative.apk"]).isError)
        let full = bridgeDir.appendingPathComponent("full.png")
        let shot = await tool("screenshot", ["max_dimension": 0, "save_path": full.path])
        precondition(!shot.isError && shot.content.first?["mimeType"] as? String == "image/png")
        check(try Data(base64Encoded: shot.content.first?["data"] as? String ?? "") == Data(contentsOf: full))
        check(await tool("screenshot").content.first?["mimeType"] as? String == "image/jpeg")

        // Folded phone: two displays, one phone listed under two serials.
        let displays = bridgeDir.appendingPathComponent("displays")
        try """
          DisplayDeviceInfo{"Built-in Screen": uniqueId="local:4630946722019192211", 2256 x 2504, modeId 1, renderFrameRate 60.00001, type INTERNAL, state OFF, committedState OFF, installOrientation 3}
          DisplayDeviceInfo{"Built-in Screen": uniqueId="local:4630946379103915412", 1080 x 2520, modeId 3, renderFrameRate 60.00001, type INTERNAL, state ON, committedState ON, installOrientation 0}
        """.write(to: displays, atomically: true, encoding: .utf8)
        let displaysText = try String(contentsOf: displays, encoding: .utf8)
        precondition(AgentBridge.activeDisplayID(displaysText) == "4630946379103915412")
        try installBridgeADB("""
        case "$*" in
          'devices -l') printf 'List of devices attached\\n192.168.1.2:38222 device\\nadb-fold._adb-tls-connect._tcp device\\n';;
          '-s '*' get-state') echo device;;
          '-s '*' shell getprop ro.product.model') echo FoldPhone;;
          '-s '*' shell getprop ro.serialno') echo SAMEPHONE;;
          '-s 192.168.1.2:38222 exec-out screencap -p') echo '[Warning] Multiple displays were found'; cat '\(screenPNG.path)';;
          '-s 192.168.1.2:38222 shell dumpsys display') cat '\(displays.path)';;
          '-s 192.168.1.2:38222 exec-out screencap -p -d 4630946379103915412') cat '\(screenPNG.path)';;
          *) exit 7;;
        esac
        """)
        let foldedShot = await tool("screenshot", ["max_dimension": 0])
        check(!foldedShot.isError && Data(base64Encoded: foldedShot.content.first?["data"] as? String ?? "") == pngBytes, "Active display is captured")
        precondition(bridgeHistory().contains("-s 192.168.1.2:38222 exec-out screencap -p -d 4630946379103915412"), "One phone under two serials needs no serial argument")

        // connect validation & Local Network permission hint.
        try installBridgeADB(mixedInventory)
        let wrongPort = await tool("connect", ["endpoint": "10.0.0.9:5555"])
        precondition(wrongPort.isError && wrongPort.text.contains("not the debugging port"))
        check(await tool("connect", ["endpoint": "not an endpoint"]).isError)
        check(await tool("connect", ["endpoint": "10.0.0.8:5555"]).text.contains("Local Network permission"), "A blocked ADB server is named as the cause")

        // Bonjour fallback prioritizes starred known devices and ignores pairing ports.
        let starredDefaultsSuite = "connect-android-bridge-star-" + UUID().uuidString
        let starredDefaults = UserDefaults(suiteName: starredDefaultsSuite)!
        starredDefaults.removePersistentDomain(forName: starredDefaultsSuite)
        defer { starredDefaults.removePersistentDomain(forName: starredDefaultsSuite) }
        PairingEngine.saveKnownDevices([
            .init(id: "STAR123", displayName: "StarPhone", model: "SM-F976U", hardwareSerial: "STAR123",
                  mdnsServiceName: "adb-STAR123-abc", tailnetIP: nil, tailnetName: nil,
                  lastEndpoint: nil, autoConnect: true, lastConnectedAt: nil)
        ], to: starredDefaults)
        try installBridgeADB("""
        case "$*" in
          'devices -l') if test -f '\(bridgeDir.path)/joined'; then printf 'List of devices attached\\n192.168.1.9:40009 device\\n'; else echo 'List of devices attached'; fi;;
          'mdns services') echo 'List of discovered mdns services';;
          'connect 192.168.1.9:40009') touch '\(bridgeDir.path)/joined'; echo connected;;
          '-s 192.168.1.9:40009 get-state') echo device;;
          '-s 192.168.1.9:40009 shell getprop ro.product.model') echo StarPhone;;
          *) exit 7;;
        esac
        """)
        var starBridge = AgentBridge(adbOverride: bridgeADB.path, defaults: starredDefaults)
        starBridge.discover = {
            [.init(name: "adb-x", type: "_adb-tls-pairing._tcp", endpoint: "192.168.1.8:37000", host: "192.168.1.8"),
             .init(name: "adb-other-xyz", type: "_adb-tls-connect._tcp", endpoint: "192.168.1.8:40002", host: "192.168.1.8"),
             .init(name: "adb-STAR123-abc", type: "_adb-tls-connect._tcp", endpoint: "192.168.1.9:40009", host: "192.168.1.9")]
        }
        let connectedStar = try await starBridge.connect(endpoint: nil, timeout: 5, window: false)
        precondition(connectedStar.serial == "192.168.1.9:40009" && connectedStar.model == "StarPhone")
        precondition(!bridgeHistory().contains("37000"), "A pairing port is never used as the debugging port")
        precondition(!bridgeHistory().contains("40002"), "Starred known phone must be tried before other advertised phones")

        // connect window fallback via --result-file (ready, cancelled, timeout).
        try installBridgeADB("""
        case "$*" in
          'devices -l') echo 'List of devices attached';;
          'mdns services') echo 'List of discovered mdns services';;
          *) exit 7;;
        esac
        """)
        check(await tool("connect", ["open_window": false]).isError)
        check(await tool("adb", ["args": ["shell", "ls"]]).text.contains("Call connect first"))
        bridge.openWindow = { url in
            try "{\"state\":\"ready\",\"device\":\"WindowPhone\",\"serial\":\"192.168.1.7:40001\"}".write(to: url, atomically: true, encoding: .utf8)
        }
        check(await tool("connect", ["timeout_seconds": 5]).text.contains("WindowPhone"))
        bridge.openWindow = { url in try "{\"state\":\"cancelled\"}".write(to: url, atomically: true, encoding: .utf8) }
        check(await tool("connect", ["timeout_seconds": 5]).isError)
        bridge.openWindow = { _ in }
        check(await tool("connect", ["timeout_seconds": 1]).text.contains("within 1 seconds"))
        precondition(!bridgeHistory().contains("kill-server"), "The bridge never restarts the shared server")

        print("PASS: all multi-device, identity conflict, Tailscale safety, USB+Wi-Fi independence, delayed launch auto-connect, dual-wireless disconnect, companion refresh, QR pairing, automation result-file, status, MCP tools, and safety checks")
    }
}
