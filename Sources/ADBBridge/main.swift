import AppKit
import Foundation
import ServiceManagement

private struct CommandResult {
    let output: String
    let exitCode: Int32
}

private enum TransportKind: String, Hashable {
    case usb
    case legacy
    case secure

    var title: String {
        switch self {
        case .usb: return "USB"
        case .legacy: return "Wi‑Fi TCP 5555"
        case .secure: return "Secure Wireless"
        }
    }
}

private struct TransportSnapshot: Hashable {
    let kind: TransportKind
    let endpoint: String
    let connected: Bool
}

private struct DeviceSnapshot: Hashable {
    let identity: String
    let serial: String
    let model: String
    let macAddress: String?
    let transports: [TransportSnapshot]

    var displayName: String {
        model.isEmpty ? serial : model
    }

    var isConnected: Bool {
        transports.contains(where: \.connected)
    }
}

private struct ADBDevice {
    let serial: String
    let state: String
    let modelHint: String?
}

private struct MDNSService {
    let instance: String
    let type: String
    let endpoint: String
}

private struct DeviceIdentity {
    let key: String
    let serial: String
    let model: String
    let macAddress: String?
}

private final class ADBController: @unchecked Sendable {
    var onStateChange: (([DeviceSnapshot], String, Bool) -> Void)?

    private let defaults = UserDefaults.standard
    private let workQueue = DispatchQueue(label: "com.neeraj.adbbridge.adb", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var busy = false

    private(set) var autoConnectEnabled: Bool
    private(set) var legacyEnabled: Bool
    private(set) var secureEnabled: Bool
    private(set) var adbOverridePath: String?
    private(set) var scrcpyFolderOverride: String?
    private(set) var scrcpyParameters: String
    private var rememberedEndpoints: [String: String]

    private enum Keys {
        static let autoConnect = "autoConnectEnabled"
        static let legacyEnabled = "legacyEnabled"
        static let secureEnabled = "secureEnabled"
        static let adbOverridePath = "adbOverridePath"
        static let scrcpyFolderOverride = "scrcpyFolderOverride"
        static let scrcpyParameters = "scrcpyParameters"
        static let rememberedEndpoints = "rememberedEndpoints"
    }

    init() {
        autoConnectEnabled = defaults.object(forKey: Keys.autoConnect) as? Bool ?? true
        legacyEnabled = defaults.object(forKey: Keys.legacyEnabled) as? Bool ?? true
        secureEnabled = defaults.object(forKey: Keys.secureEnabled) as? Bool ?? true
        adbOverridePath = defaults.string(forKey: Keys.adbOverridePath)
        scrcpyFolderOverride = defaults.string(forKey: Keys.scrcpyFolderOverride)
        scrcpyParameters = defaults.string(forKey: Keys.scrcpyParameters) ?? ""
        rememberedEndpoints = defaults.dictionary(forKey: Keys.rememberedEndpoints) as? [String: String] ?? [:]
    }

    func start() {
        timer = DispatchSource.makeTimerSource(queue: workQueue)
        timer?.schedule(deadline: .now(), repeating: .seconds(5))
        timer?.setEventHandler { [weak self] in
            self?.poll()
        }
        timer?.resume()
    }

    func setAutoConnectEnabled(_ enabled: Bool) {
        autoConnectEnabled = enabled
        defaults.set(enabled, forKey: Keys.autoConnect)
        if enabled {
            connect()
        } else {
            publish([], "Auto-connect disabled", connected: false)
        }
    }

    func setLegacyEnabled(_ enabled: Bool) {
        legacyEnabled = enabled
        defaults.set(enabled, forKey: Keys.legacyEnabled)
        refresh()
    }

    func setSecureEnabled(_ enabled: Bool) {
        secureEnabled = enabled
        defaults.set(enabled, forKey: Keys.secureEnabled)
        refresh()
    }

    func setADBOverridePath(_ path: String?) {
        adbOverridePath = path
        if let path {
            defaults.set(path, forKey: Keys.adbOverridePath)
        } else {
            defaults.removeObject(forKey: Keys.adbOverridePath)
        }
        refresh()
    }

    func setScrcpyFolderOverride(_ path: String?) {
        scrcpyFolderOverride = path
        if let path {
            defaults.set(path, forKey: Keys.scrcpyFolderOverride)
        } else {
            defaults.removeObject(forKey: Keys.scrcpyFolderOverride)
        }
        publish([], scrcpyStatus(), connected: false)
    }

    func setScrcpyParameters(_ parameters: String) {
        scrcpyParameters = parameters
        defaults.set(parameters, forKey: Keys.scrcpyParameters)
    }

    func adbStatus() -> String {
        if let adbOverridePath {
            return isExecutable(adbOverridePath) ? adbOverridePath : "Custom ADB is missing"
        }
        return adbPath() ?? "ADB not found"
    }

    func scrcpyStatus() -> String {
        guard let executable = scrcpyExecutable() else {
            return scrcpyFolderOverride == nil ? "Scrcpy is not configured" : "Scrcpy binary not found"
        }
        return "Ready • \(executable)"
    }

    func scrcpyIsAvailable() -> Bool {
        adbPath() != nil && scrcpyExecutable() != nil
    }

    func launchScrcpy(wireless: Bool) {
        workQueue.async { [weak self] in
            guard let self else { return }
            guard let adb = self.adbPath() else {
                self.publish([], "Cannot start scrcpy • ADB not found", connected: false)
                return
            }
            guard let scrcpy = self.scrcpyExecutable(), let folder = self.scrcpyFolder() else {
                self.publish([], "Cannot start scrcpy • choose a valid scrcpy folder", connected: false)
                return
            }

            let availableDevices = self.devices().filter { $0.state == "device" }
            let device = if wireless {
                availableDevices.first(where: { self.isNetworkSerial($0.serial) })
            } else {
                availableDevices.first(where: { self.isUSBDevice($0) })
            }
            guard let device else {
                let connection = wireless ? "wireless" : "USB"
                self.publish([], "Cannot start scrcpy • no \(connection) device connected", connected: false)
                return
            }

            let process = Process()
            process.executableURL = URL(fileURLWithPath: scrcpy)
            process.currentDirectoryURL = URL(fileURLWithPath: folder, isDirectory: true)
            process.arguments = self.parseArguments(self.scrcpyParameters) + ["--serial", device.serial]
            var environment = ProcessInfo.processInfo.environment
            environment["ADB"] = adb
            process.environment = environment

            do {
                try process.run()
                self.publish([], "Scrcpy started • \(wireless ? "wireless" : "USB")", connected: true)
            } catch {
                self.publish([], "Could not start scrcpy • \(error.localizedDescription)", connected: false)
            }
        }
    }

    func connect() {
        runConnection(forceReconnect: false)
    }

    // This is the main user action. It deliberately uses the USB bootstrap
    // even when automatic polling is disabled: an authorized USB ADB session
    // is enough to switch the phone to TCP 5555; no pairing PIN is needed.
    func connectWirelessly() {
        runConnection(forceReconnect: false, publishWaitingState: true, forceLegacyBootstrap: true)
    }

    func refreshNow() {
        refresh()
    }

    func reconnect() {
        runConnection(forceReconnect: true)
    }

    func disconnectAll() {
        workQueue.async { [weak self] in
            guard let self else { return }
            _ = self.runADB(["disconnect"])
            self.publish([], "Network connections disconnected", connected: false)
            self.refresh()
        }
    }

    func restartADB() {
        workQueue.async { [weak self] in
            guard let self else { return }
            _ = self.runADB(["kill-server"])
            _ = self.runADB(["start-server"])
            self.publish([], "ADB server restarted", connected: false)
            self.refresh()
        }
    }

    func pair(endpoint: String, code: String) {
        workQueue.async { [weak self] in
            guard let self else { return }
            let result = self.runADB(["pair", endpoint, code])
            if result.output.localizedCaseInsensitiveContains("successfully paired") {
                self.publish([], "Secure pairing succeeded", connected: false)
                self.refresh()
            } else {
                self.publish([], "Pairing failed • \(self.shortMessage(result.output))", connected: false)
            }
        }
    }

    func disconnectDevice(identity target: String) {
        workQueue.async { [weak self] in
            guard let self else { return }
            let devices = self.devices().filter { $0.state == "device" }
            for device in devices where self.identity(for: device.serial).key == target && self.isNetworkSerial(device.serial) {
                _ = self.runADB(["disconnect", device.serial])
            }
            self.publish([], "Device disconnected", connected: false)
            self.refresh()
        }
    }

    func removeDevice(identity target: String) {
        workQueue.async { [weak self] in
            guard let self else { return }
            let devices = self.devices().filter { $0.state == "device" }
            for device in devices where self.identity(for: device.serial).key == target && self.isNetworkSerial(device.serial) {
                _ = self.runADB(["disconnect", device.serial])
            }
            self.rememberedEndpoints.removeValue(forKey: target)
            self.saveRememberedEndpoints()
            self.publish([], "Device removed from saved connections", connected: false)
            self.refresh()
        }
    }

    private func poll() {
        guard autoConnectEnabled else {
            publish([], "Auto-connect disabled", connected: false)
            return
        }
        runConnection(forceReconnect: false)
    }

    private func refresh() {
        runConnection(forceReconnect: false, publishWaitingState: false)
    }

    private func runConnection(
        forceReconnect: Bool,
        publishWaitingState: Bool = true,
        forceLegacyBootstrap: Bool = false
    ) {
        workQueue.async { [weak self] in
            guard let self, !self.busy else { return }
            self.busy = true
            defer { self.busy = false }

            guard self.adbPath() != nil else {
                self.publish([], "ADB not found", connected: false)
                return
            }

            if forceReconnect {
                _ = self.runADB(["disconnect"])
            }

            var devices = self.devices()
            var bootstrapFailure: String?
            if forceLegacyBootstrap || self.legacyEnabled {
                for usbDevice in devices where self.isUSBDevice(usbDevice) && usbDevice.state == "device" {
                    if let failure = self.bootstrapLegacyADB(usbDevice) {
                        bootstrapFailure = failure
                    }
                }
            }

            let services = self.mdnsServices()
            if self.secureEnabled {
                for service in services where service.type == "_adb-tls-connect._tcp" {
                    _ = self.connectEndpoint(service.endpoint, restartOnFailure: false)
                }
            }

            devices = self.devices()
            var snapshots = self.snapshots(from: devices, services: services)

            if snapshots.isEmpty, let endpoint = self.rememberedEndpoints.values.first, self.legacyEnabled {
                if self.connectEndpoint(endpoint, restartOnFailure: true) {
                    devices = self.devices()
                    snapshots = self.snapshots(from: devices, services: services)
                }
            }

            let hasConnection = snapshots.contains(where: \.isConnected)
            if !snapshots.isEmpty {
                if forceLegacyBootstrap && !snapshots.contains(where: { $0.transports.contains(where: { $0.kind == .legacy }) }) {
                    let status = bootstrapFailure ?? "USB connected, but wireless ADB was not found"
                    self.publish(snapshots, status, connected: hasConnection)
                } else if forceLegacyBootstrap {
                    self.publish(snapshots, "Wireless connection ready", connected: hasConnection)
                } else {
                    self.publish(snapshots, self.summary(for: snapshots), connected: hasConnection)
                }
            } else if publishWaitingState {
                if forceLegacyBootstrap {
                    self.publish([], bootstrapFailure ?? "Connect an authorized phone by USB first", connected: false)
                } else {
                    self.publish([], "Waiting for USB or Wireless debugging", connected: false)
                }
            }
        }
    }

    private func bootstrapLegacyADB(_ device: ADBDevice) -> String? {
        guard let ip = deviceWiFiAddress(serial: device.serial) else {
            return "USB connected, but the phone's Wi‑Fi IP could not be read"
        }
        let tcpResult = runADB(["-s", device.serial, "tcpip", "5555"])
        guard tcpResult.exitCode == 0 else {
            return "USB connected, but adb tcpip failed • \(shortMessage(tcpResult.output))"
        }

        let endpoint = "\(ip):5555"
        // Android briefly restarts adbd after switching transports. Retry
        // inside connectEndpoint so a slow phone does not look like a failure.
        Thread.sleep(forTimeInterval: 0.6)
        // Do not restart the ADB server just because a network endpoint did
        // not answer. Keeping the USB transport alive lets the user retry
        // without losing the device from the menu.
        if connectEndpoint(endpoint, restartOnFailure: false) {
            let identity = identity(for: device.serial)
            rememberedEndpoints[identity.key] = endpoint
            saveRememberedEndpoints()
            return nil
        }
        return "Could not connect to \(endpoint) • check that the Mac and phone use the same Wi‑Fi"
    }

    private func snapshots(from devices: [ADBDevice], services: [MDNSService]) -> [DeviceSnapshot] {
        var grouped: [String: (identity: DeviceIdentity, transports: [TransportSnapshot])] = [:]

        for device in devices where device.state == "device" {
            let info = identity(for: device.serial, modelHint: device.modelHint)
            let transport = transport(for: device.serial, services: services)
            let endpoint = transport == .usb ? "USB" : device.serial
            let connection = TransportSnapshot(kind: transport, endpoint: endpoint, connected: true)

            if var entry = grouped[info.key] {
                if !entry.transports.contains(connection) {
                    entry.transports.append(connection)
                }
                grouped[info.key] = entry
            } else {
                grouped[info.key] = (info, [connection])
            }
        }

        return grouped.values.map { entry in
            DeviceSnapshot(
                identity: entry.identity.key,
                serial: entry.identity.serial,
                model: entry.identity.model,
                macAddress: entry.identity.macAddress,
                transports: entry.transports.sorted { $0.kind.rawValue < $1.kind.rawValue }
            )
        }.sorted { $0.displayName < $1.displayName }
    }

    private func transport(for serial: String, services: [MDNSService]) -> TransportKind {
        if !isNetworkSerial(serial) {
            return .usb
        }
        if serial.hasPrefix("adb-") || services.contains(where: { $0.instance == serial && $0.type == "_adb-tls-connect._tcp" }) {
            return .secure
        }
        if let port = serial.split(separator: ":").last, port != "5555" {
            return .secure
        }
        return .legacy
    }

    private func identity(for serial: String, modelHint: String? = nil) -> DeviceIdentity {
        let stableSerial = cleanValue(runADB(["-s", serial, "shell", "getprop", "ro.serialno"]).output)
        let modelValue = cleanValue(runADB(["-s", serial, "shell", "getprop", "ro.product.model"]).output)
        let macValue = cleanMac(runADB(["-s", serial, "shell", "cat", "/sys/class/net/wlan0/address"]).output)
        let actualSerial = stableSerial ?? serial
        let model = (modelValue ?? modelHint ?? "").replacingOccurrences(of: "_", with: " ")

        if let macValue {
            return DeviceIdentity(key: "mac:\(macValue)", serial: actualSerial, model: model, macAddress: macValue)
        }
        if let stableSerial {
            return DeviceIdentity(key: "serial:\(stableSerial)", serial: stableSerial, model: model, macAddress: nil)
        }
        return DeviceIdentity(key: "adb:\(serial)", serial: actualSerial, model: model, macAddress: nil)
    }

    private func cleanValue(_ value: String) -> String? {
        let cleaned = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned != "unknown", cleaned != "null", !cleaned.contains("error:") else { return nil }
        return cleaned
    }

    private func cleanMac(_ value: String) -> String? {
        guard let cleaned = cleanValue(value)?.lowercased(), cleaned.split(separator: ":").count == 6 else { return nil }
        guard cleaned != "00:00:00:00:00:00", cleaned != "02:00:00:00:00:00" else { return nil }
        return cleaned
    }

    private func summary(for snapshots: [DeviceSnapshot]) -> String {
        let connected = snapshots.filter(\.isConnected).count
        let deviceWord = snapshots.count == 1 ? "device" : "devices"
        return "\(connected)/\(snapshots.count) \(deviceWord) connected"
    }

    private func isUSBDevice(_ device: ADBDevice) -> Bool {
        !isNetworkSerial(device.serial) && !device.serial.hasPrefix("emulator-")
    }

    private func isNetworkSerial(_ serial: String) -> Bool {
        serial.contains(":") || serial.hasPrefix("adb-")
    }

    private func devices() -> [ADBDevice] {
        let result = runADB(["devices", "-l"])
        return result.output
            .split(separator: "\n")
            .dropFirst()
            .compactMap { line in
                let parts = line.split(whereSeparator: { $0 == "\t" || $0 == " " })
                guard parts.count >= 2 else { return nil }
                let model = parts.dropFirst(2).first(where: { $0.hasPrefix("model:") }).map { String($0.dropFirst(6)) }
                return ADBDevice(serial: String(parts[0]), state: String(parts[1]), modelHint: model)
            }
    }

    private func mdnsServices() -> [MDNSService] {
        let result = runADB(["mdns", "services"])
        return result.output
            .split(separator: "\n")
            .compactMap { line in
                let parts = line.split(whereSeparator: { $0 == "\t" || $0 == " " })
                guard parts.count >= 3, parts[0] != "List" else { return nil }
                let endpoint = String(parts[parts.count - 1])
                guard endpoint.contains(":") else { return nil }
                return MDNSService(instance: String(parts[0]), type: String(parts[1]), endpoint: endpoint)
            }
    }

    private func deviceWiFiAddress(serial: String) -> String? {
        let directProperties = [
            "dhcp.wlan0.ipaddress",
            "dhcp.wifi.ipaddress"
        ]
        for property in directProperties {
            if let address = firstIPv4(in: runADB(["-s", serial, "shell", "getprop", property]).output) {
                return address
            }
        }

        let route = runADB(["-s", serial, "shell", "ip", "-4", "route"]).output
        for line in route.split(separator: "\n") {
            let text = String(line)
            guard text.contains("wlan") || text.contains("wifi") else { continue }
            if let address = valueAfterToken("src", in: text) {
                return address
            }
        }

        let addressOutput = runADB(["-s", serial, "shell", "ip", "-4", "addr", "show", "wlan0"]).output
        if let address = valueAfterToken("inet", in: addressOutput) {
            return address
        }

        let allAddresses = runADB(["-s", serial, "shell", "ip", "-4", "addr", "show"]).output
        for line in allAddresses.split(separator: "\n") {
            let text = String(line)
            guard text.contains("wlan") || text.contains("wifi") else { continue }
            if let address = valueAfterToken("inet", in: text) {
                return address
            }
        }
        return nil
    }

    private func firstIPv4(in text: String) -> String? {
        for value in text.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" }) {
            let address = String(value).split(separator: "/").first.map(String.init) ?? ""
            let octets = address.split(separator: ".")
            if octets.count == 4, octets.allSatisfy({ Int($0) != nil }) {
                return address
            }
        }
        return nil
    }

    private func valueAfterToken(_ token: String, in text: String) -> String? {
        let parts = text.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" })
        guard let index = parts.firstIndex(of: Substring(token)), parts.indices.contains(index + 1) else { return nil }
        let value = String(parts[index + 1]).split(separator: "/").first.map(String.init) ?? ""
        let octets = value.split(separator: ".")
        guard octets.count == 4, octets.allSatisfy({ Int($0) != nil }) else { return nil }
        return value
    }

    private func connectEndpoint(_ endpoint: String, restartOnFailure: Bool) -> Bool {
        for attempt in 0..<3 {
            if connectionSucceeded(runADB(["connect", endpoint])) {
                return true
            }
            if attempt < 2 {
                Thread.sleep(forTimeInterval: 0.5)
            }
        }
        guard restartOnFailure else { return false }

        _ = runADB(["kill-server"])
        _ = runADB(["start-server"])
        Thread.sleep(forTimeInterval: 0.4)
        for attempt in 0..<3 {
            if connectionSucceeded(runADB(["connect", endpoint])) {
                return true
            }
            if attempt < 2 {
                Thread.sleep(forTimeInterval: 0.5)
            }
        }
        return false
    }

    private func connectionSucceeded(_ result: CommandResult) -> Bool {
        result.output.localizedCaseInsensitiveContains("connected") ||
        result.output.localizedCaseInsensitiveContains("already connected")
    }

    private func shortMessage(_ text: String) -> String {
        let line = text.split(separator: "\n").last.map(String.init) ?? text
        return line.count > 90 ? String(line.prefix(87)) + "…" : line
    }

    private func saveRememberedEndpoints() {
        defaults.set(rememberedEndpoints, forKey: Keys.rememberedEndpoints)
    }

    private func scrcpyFolder() -> String? {
        if let scrcpyFolderOverride {
            return FileManager.default.fileExists(atPath: scrcpyFolderOverride) ? scrcpyFolderOverride : nil
        }

        if let bundledFolder = Bundle.main.resourceURL?.appendingPathComponent("scrcpy").path,
           FileManager.default.fileExists(atPath: bundledFolder) {
            return bundledFolder
        }

        let sourceFolder = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("scrcpy").path
        return FileManager.default.fileExists(atPath: sourceFolder) ? sourceFolder : nil
    }

    private func scrcpyExecutable() -> String? {
        guard let folder = scrcpyFolder() else { return nil }
        let directPath = URL(fileURLWithPath: folder).appendingPathComponent("scrcpy").path
        if isExecutable(directPath) {
            return directPath
        }

        let appPath = URL(fileURLWithPath: folder)
            .appendingPathComponent("scrcpy.app/Contents/MacOS/scrcpy").path
        return isExecutable(appPath) ? appPath : nil
    }

    private func isExecutable(_ path: String) -> Bool {
        FileManager.default.isExecutableFile(atPath: path)
    }

    private func parseArguments(_ text: String) -> [String] {
        var arguments: [String] = []
        var current = ""
        var quote: Character?
        var escaping = false

        for character in text {
            if escaping {
                current.append(character)
                escaping = false
            } else if character == "\\" && quote != "'" {
                escaping = true
            } else if let activeQuote = quote {
                if character == activeQuote {
                    quote = nil
                } else {
                    current.append(character)
                }
            } else if character == "'" || character == "\"" {
                quote = character
            } else if character == " " || character == "\t" || character == "\n" {
                if !current.isEmpty {
                    arguments.append(current)
                    current = ""
                }
            } else {
                current.append(character)
            }
        }

        if escaping {
            current.append("\\")
        }
        if !current.isEmpty {
            arguments.append(current)
        }
        return arguments
    }

    private func adbPath() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if let adbOverridePath {
            return isExecutable(adbOverridePath) ? adbOverridePath : nil
        }

        var candidates = [
            "\(home)/Library/Android/sdk/platform-tools/adb",
            "/opt/homebrew/bin/adb",
            "/usr/local/bin/adb",
            "/usr/bin/adb"
        ]

        if let path = ProcessInfo.processInfo.environment["PATH"] {
            candidates += path.split(separator: ":").map { "\($0)/adb" }
        }

        if let bundledADB = Bundle.main.resourceURL?.appendingPathComponent("scrcpy/adb").path {
            candidates.append(bundledADB)
        }

        if let androidHome = ProcessInfo.processInfo.environment["ANDROID_HOME"] {
            candidates.insert("\(androidHome)/platform-tools/adb", at: 0)
        }
        if let androidSdkRoot = ProcessInfo.processInfo.environment["ANDROID_SDK_ROOT"] {
            candidates.insert("\(androidSdkRoot)/platform-tools/adb", at: 0)
        }

        return candidates.first(where: isExecutable)
    }

    private func runADB(_ arguments: [String]) -> CommandResult {
        guard let adb = adbPath() else {
            return CommandResult(output: "adb not found", exitCode: 127)
        }

        let process = Process()
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.executableURL = URL(fileURLWithPath: adb)
        process.arguments = arguments
        process.standardOutput = outputPipe
        process.standardError = errorPipe

        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            return CommandResult(output: error.localizedDescription, exitCode: 127)
        }

        let output = outputPipe.fileHandleForReading.readDataToEndOfFile()
        let error = errorPipe.fileHandleForReading.readDataToEndOfFile()
        let text = String(data: output + error, encoding: .utf8) ?? ""
        return CommandResult(output: text.trimmingCharacters(in: .whitespacesAndNewlines), exitCode: process.terminationStatus)
    }

    private func publish(_ snapshots: [DeviceSnapshot], _ status: String, connected: Bool) {
        DispatchQueue.main.async { [weak self] in
            self?.onStateChange?(snapshots, status, connected)
        }
    }
}

@MainActor
private final class AppDelegate: NSObject, NSApplicationDelegate {
    private let controller = ADBController()
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let statusMenuItem = NSMenuItem(title: "Starting…", action: nil, keyEquivalent: "")
    private let devicesMenuItem = NSMenuItem(title: "Devices", action: nil, keyEquivalent: "")
    private let connectWirelessItem = NSMenuItem(title: "Connect wirelessly from USB", action: nil, keyEquivalent: "c")
    private let disconnectItem = NSMenuItem(title: "Disconnect wireless", action: nil, keyEquivalent: "d")
    private let scrcpyMenuItem = NSMenuItem(title: "Scrcpy", action: nil, keyEquivalent: "")
    private let scrcpyStatusItem = NSMenuItem(title: "Checking scrcpy…", action: nil, keyEquivalent: "")
    private let scrcpyUSBItem = NSMenuItem(title: "Mirror phone over USB", action: nil, keyEquivalent: "")
    private let scrcpyWirelessItem = NSMenuItem(title: "Mirror phone over wireless", action: nil, keyEquivalent: "")
    private let scrcpyFolderItem = NSMenuItem(title: "Choose scrcpy folder…", action: nil, keyEquivalent: "")
    private let scrcpyParametersItem = NSMenuItem(title: "Set scrcpy command parameters…", action: nil, keyEquivalent: "")
    private let autoConnectItem = NSMenuItem(title: "Auto-connect", action: nil, keyEquivalent: "")
    private let legacyItem = NSMenuItem(title: "USB → Wi‑Fi TCP 5555", action: nil, keyEquivalent: "")
    private let secureItem = NSMenuItem(title: "Secure Wireless discovery", action: nil, keyEquivalent: "")
    private let adbBinaryItem = NSMenuItem(title: "Choose ADB binary…", action: nil, keyEquivalent: "")
    private let defaultADBItem = NSMenuItem(title: "Use system/default ADB", action: nil, keyEquivalent: "")
    private let launchAtLoginItem = NSMenuItem(title: "Launch at Login", action: nil, keyEquivalent: "")

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        configureMenu()

        controller.onStateChange = { [weak self] snapshots, status, connected in
            self?.updateMenu(snapshots: snapshots, status: status, connected: connected)
        }
        controller.start()
        updateOptionStates()
    }

    private func configureMenu() {
        let menu = NSMenu()
        statusMenuItem.isEnabled = false
        menu.addItem(statusMenuItem)
        menu.addItem(.separator())

        connectWirelessItem.target = self
        connectWirelessItem.action = #selector(connectWirelessly)
        menu.addItem(connectWirelessItem)

        disconnectItem.target = self
        disconnectItem.action = #selector(disconnectAll)
        menu.addItem(disconnectItem)

        devicesMenuItem.submenu = NSMenu()
        menu.addItem(devicesMenuItem)
        menu.addItem(.separator())

        let pairItem = NSMenuItem(title: "Pair secure wireless manually…", action: #selector(pairDevice), keyEquivalent: "p")
        pairItem.target = self
        menu.addItem(pairItem)

        let scrcpyMenu = NSMenu()
        scrcpyStatusItem.isEnabled = false
        scrcpyMenu.addItem(scrcpyStatusItem)
        scrcpyMenu.addItem(.separator())

        scrcpyUSBItem.target = self
        scrcpyUSBItem.action = #selector(launchScrcpyUSB)
        scrcpyMenu.addItem(scrcpyUSBItem)

        scrcpyWirelessItem.target = self
        scrcpyWirelessItem.action = #selector(launchScrcpyWireless)
        scrcpyMenu.addItem(scrcpyWirelessItem)
        scrcpyMenu.addItem(.separator())

        scrcpyFolderItem.target = self
        scrcpyFolderItem.action = #selector(chooseScrcpyFolder)
        scrcpyMenu.addItem(scrcpyFolderItem)

        scrcpyParametersItem.target = self
        scrcpyParametersItem.action = #selector(editScrcpyParameters)
        scrcpyMenu.addItem(scrcpyParametersItem)
        scrcpyMenuItem.submenu = scrcpyMenu
        menu.addItem(scrcpyMenuItem)

        let settingsItem = NSMenuItem(title: "Settings", action: nil, keyEquivalent: "")
        let settingsMenu = NSMenu()

        autoConnectItem.target = self
        autoConnectItem.action = #selector(toggleAutoConnect)
        settingsMenu.addItem(autoConnectItem)

        legacyItem.target = self
        legacyItem.action = #selector(toggleLegacy)
        settingsMenu.addItem(legacyItem)

        secureItem.target = self
        secureItem.action = #selector(toggleSecure)
        settingsMenu.addItem(secureItem)

        adbBinaryItem.target = self
        adbBinaryItem.action = #selector(chooseADB)
        settingsMenu.addItem(adbBinaryItem)

        defaultADBItem.target = self
        defaultADBItem.action = #selector(useDefaultADB)
        settingsMenu.addItem(defaultADBItem)

        let restartItem = NSMenuItem(title: "Restart ADB server", action: #selector(restartADB), keyEquivalent: "")
        restartItem.target = self
        settingsMenu.addItem(restartItem)

        settingsMenu.addItem(.separator())
        launchAtLoginItem.target = self
        launchAtLoginItem.action = #selector(toggleLaunchAtLogin)
        settingsMenu.addItem(launchAtLoginItem)

        settingsItem.submenu = settingsMenu
        menu.addItem(settingsItem)
        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit ADB Bridge", action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
        updateMenu(snapshots: [], status: "Waiting for USB or Wireless debugging", connected: false)
    }

    private func updateMenu(snapshots: [DeviceSnapshot], status: String, connected: Bool) {
        statusMenuItem.title = status
        rebuildDevicesMenu(snapshots)

        updateStatusIcon(snapshots: snapshots, status: status, connected: connected)
        statusItem.button?.toolTip = "ADB Bridge: \(status)"
        updateToolMenu()
    }

    private func updateStatusIcon(snapshots: [DeviceSnapshot], status: String, connected: Bool) {
        let lowerStatus = status.lowercased()
        let hasUSB = snapshots.contains { device in
            device.transports.contains { $0.kind == .usb }
        }
        let hasWireless = snapshots.contains { device in
            device.transports.contains { $0.kind == .legacy || $0.kind == .secure }
        }
        let isError = ["failed", "cannot", "could not", "not found", "missing", "error"]
            .contains { lowerStatus.contains($0) }
        let isBusy = ["starting", "connecting", "pairing", "reconnecting"]
            .contains { lowerStatus.contains($0) }

        let symbol: String
        let color: NSColor
        if isError {
            symbol = "exclamationmark.triangle.fill"
            color = .systemRed
        } else if isBusy {
            symbol = "arrow.triangle.2.circlepath"
            color = .systemOrange
        } else if hasWireless || (connected && lowerStatus.contains("scrcpy started")) {
            symbol = "link.circle.fill"
            color = .systemGreen
        } else if hasUSB {
            symbol = "cable.connector"
            color = .systemBlue
        } else {
            symbol = "link.circle"
            color = .secondaryLabelColor
        }

        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: status)
            ?? NSImage(systemSymbolName: "link.circle", accessibilityDescription: status)
        image?.isTemplate = true
        statusItem.button?.image = image
        statusItem.button?.contentTintColor = color
    }

    private func updateToolMenu() {
        let available = controller.scrcpyIsAvailable()
        scrcpyStatusItem.title = controller.scrcpyStatus()
        scrcpyUSBItem.isHidden = !available
        scrcpyWirelessItem.isHidden = !available
        scrcpyParametersItem.title = controller.scrcpyParameters.isEmpty
            ? "Set scrcpy command parameters…"
            : "Edit scrcpy command parameters…"
        adbBinaryItem.title = "ADB binary… (\(shortPath(controller.adbStatus())))"
        defaultADBItem.isEnabled = controller.adbOverridePath != nil
    }

    private func shortPath(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path.hasPrefix(home) {
            return "~" + String(path.dropFirst(home.count))
        }
        let components = path.split(separator: "/")
        return components.count > 2 ? "…/\(components.suffix(2).joined(separator: "/"))" : path
    }

    private func rebuildDevicesMenu(_ devices: [DeviceSnapshot]) {
        let submenu = NSMenu()
        if devices.isEmpty {
            let empty = NSMenuItem(title: "Connect a phone by USB to begin", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            submenu.addItem(empty)
        } else {
            for device in devices {
                let item = NSMenuItem(title: "\(device.displayName) — \(connectionSummary(device))", action: nil, keyEquivalent: "")
                item.submenu = deviceSubmenu(device)
                submenu.addItem(item)
            }
        }
        devicesMenuItem.submenu = submenu
    }

    private func deviceSubmenu(_ device: DeviceSnapshot) -> NSMenu {
        let menu = NSMenu()

        let identity = NSMenuItem(title: "Identity: \(identityLabel(device))", action: nil, keyEquivalent: "")
        identity.isEnabled = false
        menu.addItem(identity)

        for transport in device.transports {
            let state = transport.connected ? "Connected" : "Available"
            let endpoint = transport.endpoint == "USB" ? "USB" : transport.endpoint
            let item = NSMenuItem(title: "\(transport.kind.title): \(state) • \(endpoint)", action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }

        menu.addItem(.separator())
        menu.addItem(actionItem("Disconnect network connection", selector: #selector(disconnectDevice(_:)), identity: device.identity))
        menu.addItem(actionItem("Remove saved device", selector: #selector(removeDevice(_:)), identity: device.identity))
        return menu
    }

    private func actionItem(_ title: String, selector: Selector, identity: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
        item.target = self
        item.representedObject = identity
        return item
    }

    private func connectionSummary(_ device: DeviceSnapshot) -> String {
        let connected = device.transports.filter(\.connected).map { $0.kind.title }
        return connected.isEmpty ? "Not connected" : connected.joined(separator: ", ")
    }

    private func identityLabel(_ device: DeviceSnapshot) -> String {
        if let mac = device.macAddress {
            return "MAC \(mac)"
        }
        return "Serial \(device.serial)"
    }

    private func updateOptionStates() {
        autoConnectItem.state = controller.autoConnectEnabled ? .on : .off
        legacyItem.state = controller.legacyEnabled ? .on : .off
        secureItem.state = controller.secureEnabled ? .on : .off
        launchAtLoginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    @objc private func toggleAutoConnect() {
        controller.setAutoConnectEnabled(!controller.autoConnectEnabled)
        updateOptionStates()
    }

    @objc private func toggleLegacy() {
        controller.setLegacyEnabled(!controller.legacyEnabled)
        updateOptionStates()
    }

    @objc private func toggleSecure() {
        controller.setSecureEnabled(!controller.secureEnabled)
        updateOptionStates()
    }

    @objc private func connectWirelessly() {
        controller.connectWirelessly()
    }

    @objc private func disconnectAll() {
        controller.disconnectAll()
    }

    @objc private func launchScrcpyUSB() {
        controller.launchScrcpy(wireless: false)
    }

    @objc private func launchScrcpyWireless() {
        controller.launchScrcpy(wireless: true)
    }

    @objc private func chooseADB() {
        let panel = NSOpenPanel()
        panel.title = "Choose ADB binary"
        panel.prompt = "Choose"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        controller.setADBOverridePath(url.path)
        updateToolMenu()
    }

    @objc private func useDefaultADB() {
        controller.setADBOverridePath(nil)
        updateToolMenu()
    }

    @objc private func chooseScrcpyFolder() {
        let panel = NSOpenPanel()
        panel.title = "Choose scrcpy folder"
        panel.prompt = "Choose"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        controller.setScrcpyFolderOverride(url.path)
        updateToolMenu()
    }

    @objc private func editScrcpyParameters() {
        let alert = NSAlert()
        alert.messageText = "Scrcpy command parameters"
        alert.informativeText = "Optional parameters passed to scrcpy every time. Example: --always-on-top --video-bit-rate=8M"

        let field = NSTextField(string: controller.scrcpyParameters)
        field.frame = NSRect(x: 0, y: 0, width: 420, height: 26)
        field.placeholderString = "--always-on-top --video-bit-rate=8M"
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        controller.setScrcpyParameters(field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines))
        updateToolMenu()
    }

    @objc private func restartADB() {
        controller.restartADB()
    }

    @objc private func disconnectDevice(_ sender: NSMenuItem) {
        guard let identity = sender.representedObject as? String else { return }
        controller.disconnectDevice(identity: identity)
    }

    @objc private func removeDevice(_ sender: NSMenuItem) {
        guard let identity = sender.representedObject as? String else { return }
        controller.removeDevice(identity: identity)
    }

    @objc private func pairDevice() {
        let alert = NSAlert()
        alert.messageText = "Pair Secure Wireless Device"
        alert.informativeText = "On the phone, open Wireless debugging → Pair device with pairing code. Enter the IP:port and six-digit PIN shown there."

        let view = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 74))
        let endpointLabel = NSTextField(labelWithString: "Pairing IP:port")
        endpointLabel.frame = NSRect(x: 0, y: 48, width: 112, height: 20)
        let endpointField = NSTextField(frame: NSRect(x: 120, y: 45, width: 200, height: 24))
        endpointField.placeholderString = "192.168.1.147:43027"

        let codeLabel = NSTextField(labelWithString: "PIN")
        codeLabel.frame = NSRect(x: 0, y: 12, width: 112, height: 20)
        let codeField = NSTextField(frame: NSRect(x: 120, y: 9, width: 200, height: 24))
        codeField.placeholderString = "123456"

        view.addSubview(endpointLabel)
        view.addSubview(endpointField)
        view.addSubview(codeLabel)
        view.addSubview(codeField)
        alert.accessoryView = view
        alert.addButton(withTitle: "Pair")
        alert.addButton(withTitle: "Cancel")

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let endpoint = endpointField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let code = codeField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !endpoint.isEmpty, !code.isEmpty else { return }
        controller.pair(endpoint: endpoint, code: code)
    }

    @objc private func forgetPairing(_ sender: NSMenuItem) {
        guard let identity = sender.representedObject as? String else { return }
        let alert = NSAlert()
        alert.messageText = "Forget secure pairing"
        alert.informativeText = "ADB can disconnect the host connection, but Android controls the paired-device list. On the phone, open Developer options → Wireless debugging → Paired devices → this Mac → Forget."
        alert.addButton(withTitle: "Disconnect and clear saved device")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn {
            controller.removeDevice(identity: identity)
        }
    }

    @objc private func toggleLaunchAtLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
            updateOptionStates()
        } catch {
            updateMenu(snapshots: [], status: "Login item error • \(error.localizedDescription)", connected: false)
        }
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}

let application = NSApplication.shared
private let delegate = AppDelegate()
application.delegate = delegate
application.run()
