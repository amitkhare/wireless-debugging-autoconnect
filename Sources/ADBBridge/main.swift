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

private enum ScrcpyMode: String, CaseIterable {
    case screen
    case camera
    case app

    var title: String {
        switch self {
        case .screen: return "Full phone screen"
        case .camera: return "Camera"
        case .app: return "Isolated app"
        }
    }
}

private struct ScrcpyLaunchRequest {
    let identity: String
    let mode: ScrcpyMode
    let wireless: Bool
}

private enum ScrcpyCameraSource {
    static let automatic = ""
    static let front = "front"
    static let back = "back"
    static let external = "external"
}

private struct ScrcpyCameraSourceRequest {
    let identity: String
    let source: String
}

private struct ScrcpyCameraTorchRequest {
    let identity: String
    let enabled: Bool
}

private struct ScrcpyAudioRequest {
    let identity: String
    let mode: ScrcpyMode
    let wireless: Bool
    let muted: Bool
}

private struct ScrcpyRotationRequest {
    let identity: String
    let mode: ScrcpyMode
    let wireless: Bool
    let rotation: String
}

private struct ScrcpyFeedStatus {
    let deviceLabel: String
    let mode: ScrcpyMode
    let wireless: Bool
    let running: Bool
}

private struct ScrcpySession {
    let process: Process
    let identity: String
    let deviceLabel: String
    let mode: ScrcpyMode
    let wireless: Bool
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
    private(set) var scrcpyAppPackage: String
    private var scrcpyCameraSources: [String: String]
    private var scrcpyCameraTorch: [String: Bool]
    private var scrcpyAudioMute: [String: Bool]
    private var scrcpyRotations: [String: String]
    private var rememberedEndpoints: [String: String]
    private var scrcpyProcesses: [String: ScrcpySession] = [:]

    private enum Keys {
        static let autoConnect = "autoConnectEnabled"
        static let legacyEnabled = "legacyEnabled"
        static let secureEnabled = "secureEnabled"
        static let adbOverridePath = "adbOverridePath"
        static let scrcpyFolderOverride = "scrcpyFolderOverride"
        static let scrcpyParameters = "scrcpyParameters"
        static let scrcpyAppPackage = "scrcpyAppPackage"
        static let scrcpyCameraSources = "scrcpyCameraSources"
        static let scrcpyCameraTorch = "scrcpyCameraTorch"
        static let scrcpyAudioMute = "scrcpyAudioMute"
        static let scrcpyRotations = "scrcpyRotations"
        static let rememberedEndpoints = "rememberedEndpoints"
    }

    init() {
        autoConnectEnabled = defaults.object(forKey: Keys.autoConnect) as? Bool ?? true
        legacyEnabled = defaults.object(forKey: Keys.legacyEnabled) as? Bool ?? true
        secureEnabled = defaults.object(forKey: Keys.secureEnabled) as? Bool ?? true
        adbOverridePath = defaults.string(forKey: Keys.adbOverridePath)
        scrcpyFolderOverride = defaults.string(forKey: Keys.scrcpyFolderOverride)
        scrcpyParameters = defaults.string(forKey: Keys.scrcpyParameters) ?? ""
        scrcpyAppPackage = defaults.string(forKey: Keys.scrcpyAppPackage) ?? ""
        scrcpyCameraSources = defaults.dictionary(forKey: Keys.scrcpyCameraSources) as? [String: String] ?? [:]
        scrcpyCameraTorch = defaults.dictionary(forKey: Keys.scrcpyCameraTorch) as? [String: Bool] ?? [:]
        scrcpyAudioMute = defaults.dictionary(forKey: Keys.scrcpyAudioMute) as? [String: Bool] ?? [:]
        scrcpyRotations = defaults.dictionary(forKey: Keys.scrcpyRotations) as? [String: String] ?? [:]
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
            workQueue.async { [weak self] in
                self?.publishCurrentDevices("Auto-connect disabled")
            }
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
        workQueue.async { [weak self] in
            self?.publishCurrentDevices("Scrcpy folder updated")
        }
    }

    func setScrcpyParameters(_ parameters: String) {
        scrcpyParameters = parameters
        defaults.set(parameters, forKey: Keys.scrcpyParameters)
    }

    func setScrcpyAppPackage(_ package: String) {
        scrcpyAppPackage = package
        defaults.set(package, forKey: Keys.scrcpyAppPackage)
    }

    func clearScrcpyAppPackage() {
        setScrcpyAppPackage("")
    }

    func scrcpyCameraSource(for identity: String) -> String {
        scrcpyCameraSources[identity] ?? ScrcpyCameraSource.automatic
    }

    func setScrcpyCameraSource(_ source: String, for identity: String) {
        if source == ScrcpyCameraSource.automatic {
            scrcpyCameraSources.removeValue(forKey: identity)
        } else {
            scrcpyCameraSources[identity] = source
        }
        defaults.set(scrcpyCameraSources, forKey: Keys.scrcpyCameraSources)
    }

    func scrcpyCameraTorchEnabled(for identity: String) -> Bool {
        scrcpyCameraTorch[identity] ?? false
    }

    func setScrcpyCameraTorchEnabled(_ enabled: Bool, for identity: String) {
        scrcpyCameraTorch[identity] = enabled
        defaults.set(scrcpyCameraTorch, forKey: Keys.scrcpyCameraTorch)

        // Restart only active camera feeds for this device. Screen and app
        // feeds do not use the camera torch and are left untouched.
        workQueue.async { [weak self] in
            guard let self else { return }
            let sessions = self.scrcpyProcesses.values.filter {
                $0.identity == identity && $0.mode == .camera
            }
            for session in sessions {
                let key = self.scrcpyFeedKey(identity: identity, mode: .camera, wireless: session.wireless)
                self.scrcpyProcesses.removeValue(forKey: key)
                if session.process.isRunning {
                    session.process.terminate()
                }
                self.launchScrcpy(mode: .camera, wireless: session.wireless, identity: identity)
            }
        }
    }

    func scrcpyAudioIsMuted(for identity: String, mode: ScrcpyMode, wireless: Bool) -> Bool {
        scrcpyAudioMute[scrcpyFeedKey(identity: identity, mode: mode, wireless: wireless)] ?? false
    }

    func setScrcpyAudioMuted(_ muted: Bool, identity: String, mode: ScrcpyMode, wireless: Bool) {
        let key = scrcpyFeedKey(identity: identity, mode: mode, wireless: wireless)
        scrcpyAudioMute[key] = muted
        defaults.set(scrcpyAudioMute, forKey: Keys.scrcpyAudioMute)

        // --no-audio is a launch-time scrcpy option, so restart only the feed
        // whose mute state changed.
        workQueue.async { [weak self] in
            guard let self, let session = self.scrcpyProcesses.removeValue(forKey: key) else { return }
            if session.process.isRunning {
                session.process.terminate()
            }
            self.launchScrcpy(mode: mode, wireless: wireless, identity: identity)
        }
    }

    func scrcpyRotation(for identity: String, mode: ScrcpyMode, wireless: Bool) -> String {
        scrcpyRotations[scrcpyFeedKey(identity: identity, mode: mode, wireless: wireless)] ?? "0"
    }

    func setScrcpyRotation(_ rotation: String, identity: String, mode: ScrcpyMode, wireless: Bool) {
        let allowedRotations = ["0", "90", "180", "270"]
        guard allowedRotations.contains(rotation) else { return }

        let key = scrcpyFeedKey(identity: identity, mode: mode, wireless: wireless)
        scrcpyRotations[key] = rotation
        defaults.set(scrcpyRotations, forKey: Keys.scrcpyRotations)

        // If this feed is already running, restart only that feed so the new
        // capture orientation takes effect without disturbing other feeds.
        workQueue.async { [weak self] in
            guard let self, self.scrcpyProcesses[key] != nil else { return }
            if let session = self.scrcpyProcesses.removeValue(forKey: key), session.process.isRunning {
                session.process.terminate()
            }
            self.launchScrcpy(mode: mode, wireless: wireless, identity: identity)
        }
    }

    func listScrcpyCameras(
        identity targetIdentity: String,
        completion: @escaping @Sendable @MainActor (String) -> Void
    ) {
        workQueue.async { [weak self] in
            guard let self else { return }
            guard let adb = self.adbPath(), let scrcpy = self.scrcpyExecutable() else {
                Task { @MainActor in completion("ADB or scrcpy was not found.") }
                return
            }
            guard let device = self.devices().first(where: {
                $0.state == "device" && self.identity(for: $0.serial).key == targetIdentity
            }) else {
                Task { @MainActor in completion("This device is no longer connected.") }
                return
            }

            let process = Process()
            let outputPipe = Pipe()
            let errorPipe = Pipe()
            process.executableURL = URL(fileURLWithPath: scrcpy)
            process.arguments = ["--list-cameras", "--serial", device.serial]
            process.currentDirectoryURL = self.scrcpyFolder().map { URL(fileURLWithPath: $0, isDirectory: true) }
            process.standardOutput = outputPipe
            process.standardError = errorPipe
            var environment = ProcessInfo.processInfo.environment
            environment["ADB"] = adb
            process.environment = environment

            do {
                try process.run()
                process.waitUntilExit()
                let output = outputPipe.fileHandleForReading.readDataToEndOfFile()
                let error = errorPipe.fileHandleForReading.readDataToEndOfFile()
                let text = String(data: output + error, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    ?? "No camera information returned."
                Task { @MainActor in completion(text.isEmpty ? "No camera information returned." : text) }
            } catch {
                Task { @MainActor in completion("Could not list cameras • \(error.localizedDescription)") }
            }
        }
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

    func scrcpyFeedStatuses() -> [ScrcpyFeedStatus] {
        workQueue.sync {
            scrcpyProcesses.values.map {
                ScrcpyFeedStatus(
                    deviceLabel: $0.deviceLabel,
                    mode: $0.mode,
                    wireless: $0.wireless,
                    running: $0.process.isRunning
                )
            }.sorted {
                if $0.deviceLabel == $1.deviceLabel {
                    if $0.mode.title == $1.mode.title {
                        return !$0.wireless && $1.wireless
                    }
                    return $0.mode.title < $1.mode.title
                }
                return $0.deviceLabel < $1.deviceLabel
            }
        }
    }

    func launchScrcpy(mode: ScrcpyMode, wireless: Bool, identity targetIdentity: String) {
        workQueue.async { [weak self] in
            guard let self else { return }
            guard let adb = self.adbPath() else {
                self.publishCurrentStatus("Cannot start scrcpy • ADB not found")
                return
            }
            guard let scrcpy = self.scrcpyExecutable(), let folder = self.scrcpyFolder() else {
                self.publishCurrentStatus("Cannot start scrcpy • choose a valid scrcpy folder")
                return
            }

            let availableDevices = self.devices().filter { $0.state == "device" }
            let device = availableDevices.first { device in
                let matchesTransport = wireless ? self.isNetworkSerial(device.serial) : self.isUSBDevice(device)
                return matchesTransport && self.identity(for: device.serial).key == targetIdentity
            }
            guard let device else {
                let connection = wireless ? "wireless" : "USB"
                self.publishCurrentStatus("Cannot start scrcpy • no \(connection) transport connected for this device")
                return
            }

            if mode == .app && self.scrcpyAppPackage.isEmpty {
                self.publishCurrentStatus("Set an app package before using Isolated app")
                return
            }

            let deviceInfo = self.identity(for: device.serial)
            let deviceLabel = deviceInfo.model.isEmpty
                ? deviceInfo.serial
                : "\(deviceInfo.model) • \(deviceInfo.serial)"
            let sessionKey = self.scrcpyFeedKey(identity: targetIdentity, mode: mode, wireless: wireless)

            if let previous = self.scrcpyProcesses.removeValue(forKey: sessionKey), previous.process.isRunning {
                previous.process.terminate()
                Thread.sleep(forTimeInterval: 0.2)
            }

            let process = Process()
            process.executableURL = URL(fileURLWithPath: scrcpy)
            process.currentDirectoryURL = URL(fileURLWithPath: folder, isDirectory: true)
            var arguments = self.parseArguments(self.scrcpyParameters)
            switch mode {
            case .screen:
                break
            case .camera:
                arguments += ["--video-source=camera"]
                if self.scrcpyCameraTorchEnabled(for: targetIdentity) {
                    arguments += ["--camera-torch"]
                }
                let cameraSource = self.scrcpyCameraSource(for: targetIdentity)
                if !cameraSource.isEmpty {
                    if [ScrcpyCameraSource.front, ScrcpyCameraSource.back, ScrcpyCameraSource.external].contains(cameraSource) {
                        arguments += ["--camera-facing=\(cameraSource)"]
                    } else if cameraSource.hasPrefix("id:") {
                        let cameraID = String(cameraSource.dropFirst(3))
                        if !cameraID.isEmpty {
                            arguments += ["--camera-id=\(cameraID)"]
                        }
                    }
                }
            case .app:
                arguments += ["--new-display", "--start-app=+\(self.scrcpyAppPackage)"]
            }
            let rotation = self.scrcpyRotation(for: targetIdentity, mode: mode, wireless: wireless)
            if rotation != "0" {
                arguments += ["--capture-orientation=\(rotation)"]
            }
            if self.scrcpyAudioIsMuted(for: targetIdentity, mode: mode, wireless: wireless) {
                arguments += ["--no-audio"]
            }
            arguments += [
                "--window-title=ADB Bridge • \(mode.title) • \(wireless ? "Wireless" : "USB") • \(deviceInfo.serial)",
                "--serial",
                device.serial
            ]
            process.arguments = arguments
            var environment = ProcessInfo.processInfo.environment
            environment["ADB"] = adb
            process.environment = environment

            do {
                process.terminationHandler = { [weak self] terminatedProcess in
                    guard let self else { return }
                    self.workQueue.async {
                        guard let current = self.scrcpyProcesses[sessionKey], current.process === terminatedProcess else { return }
                        self.scrcpyProcesses.removeValue(forKey: sessionKey)
                        self.publishCurrentStatus("Scrcpy window closed")
                    }
                }
                try process.run()
                self.scrcpyProcesses[sessionKey] = ScrcpySession(
                    process: process,
                    identity: targetIdentity,
                    deviceLabel: deviceLabel,
                    mode: mode,
                    wireless: wireless
                )
                self.publishCurrentStatus("Scrcpy \(mode.title.lowercased()) started • \(wireless ? "wireless" : "USB")")
            } catch {
                self.publishCurrentStatus("Could not start scrcpy • \(error.localizedDescription)")
            }
        }
    }

    func stopScrcpy(identity targetIdentity: String) {
        workQueue.async { [weak self] in
            guard let self else { return }
            let sessionKeys = self.scrcpyProcesses.compactMap { key, session in
                session.identity == targetIdentity ? key : nil
            }
            for key in sessionKeys {
                if let session = self.scrcpyProcesses.removeValue(forKey: key), session.process.isRunning {
                    session.process.terminate()
                }
            }
            self.publishCurrentStatus("Scrcpy stopped")
        }
    }

    func stopAllScrcpy() {
        workQueue.async { [weak self] in
            guard let self else { return }
            for session in self.scrcpyProcesses.values where session.process.isRunning {
                session.process.terminate()
            }
            self.scrcpyProcesses.removeAll()
            self.publishCurrentStatus("Scrcpy stopped")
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
            self.publishCurrentDevices("Network connections disconnected")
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
            self.publishCurrentDevices("Device disconnected")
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
            self.scrcpyCameraSources.removeValue(forKey: target)
            self.scrcpyCameraTorch.removeValue(forKey: target)
            self.scrcpyRotations = self.scrcpyRotations.filter { !$0.key.hasPrefix("\(target)|") }
            self.scrcpyAudioMute = self.scrcpyAudioMute.filter { !$0.key.hasPrefix("\(target)|") }
            self.saveRememberedEndpoints()
            self.defaults.set(self.scrcpyCameraSources, forKey: Keys.scrcpyCameraSources)
            self.defaults.set(self.scrcpyCameraTorch, forKey: Keys.scrcpyCameraTorch)
            self.defaults.set(self.scrcpyRotations, forKey: Keys.scrcpyRotations)
            self.defaults.set(self.scrcpyAudioMute, forKey: Keys.scrcpyAudioMute)
            self.publishCurrentDevices("Device removed from saved connections")
        }
    }

    private func scrcpyFeedKey(identity: String, mode: ScrcpyMode, wireless: Bool) -> String {
        "\(identity)|\(mode.rawValue)|\(wireless ? "wireless" : "usb")"
    }

    private func poll() {
        guard autoConnectEnabled else {
            publishCurrentDevices("Auto-connect disabled")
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
            if self.legacyEnabled {
                self.reconnectRememberedEndpoints(knownDevices: devices)
                devices = self.devices()
            }
            let snapshots = self.snapshots(from: devices, services: services)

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

    private func reconnectRememberedEndpoints(knownDevices: [ADBDevice]) {
        let connectedEndpoints = Set(
            knownDevices
                .filter { $0.state == "device" && isNetworkSerial($0.serial) }
                .map(\.serial)
        )
        for endpoint in rememberedEndpoints.values where !connectedEndpoints.contains(endpoint) {
            _ = connectEndpoint(endpoint, restartOnFailure: false)
        }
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

    private func publishCurrentStatus(_ status: String) {
        let currentDevices = devices()
        let currentServices = mdnsServices()
        let currentSnapshots = snapshots(from: currentDevices, services: currentServices)
        publish(currentSnapshots, status, connected: currentSnapshots.contains(where: \.isConnected))
    }

    private func publishCurrentDevices(_ status: String) {
        let currentDevices = devices()
        let currentServices = mdnsServices()
        let currentSnapshots = snapshots(from: currentDevices, services: currentServices)
        publish(currentSnapshots, status, connected: currentSnapshots.contains(where: \.isConnected))
    }
}

@MainActor
private final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let controller = ADBController()
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private var latestSnapshots: [DeviceSnapshot] = []
    private var statusMenuIsOpen = false
    private let statusMenuItem = NSMenuItem(title: "Starting…", action: nil, keyEquivalent: "")
    private let devicesMenuItem = NSMenuItem(title: "Devices", action: nil, keyEquivalent: "")
    private let connectWirelessItem = NSMenuItem(title: "Connect wirelessly from USB", action: nil, keyEquivalent: "c")
    private let disconnectItem = NSMenuItem(title: "Disconnect wireless", action: nil, keyEquivalent: "d")
    private let scrcpyMenuItem = NSMenuItem(title: "Scrcpy", action: nil, keyEquivalent: "")
    private let scrcpyStatusItem = NSMenuItem(title: "Checking scrcpy…", action: nil, keyEquivalent: "")
    private let scrcpyFeedsItem = NSMenuItem(title: "Active scrcpy feeds", action: nil, keyEquivalent: "")
    private let scrcpyAppPackageItem = NSMenuItem(title: "Set isolated app package…", action: nil, keyEquivalent: "")
    private let clearScrcpyAppPackageItem = NSMenuItem(title: "Clear isolated app package", action: nil, keyEquivalent: "")
    private let scrcpyStopAllItem = NSMenuItem(title: "Stop all scrcpy windows", action: nil, keyEquivalent: "")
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
        menu.delegate = self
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
        scrcpyFeedsItem.isEnabled = true
        scrcpyMenu.addItem(scrcpyFeedsItem)
        scrcpyMenu.addItem(.separator())

        scrcpyAppPackageItem.target = self
        scrcpyAppPackageItem.action = #selector(setScrcpyAppPackage)
        scrcpyMenu.addItem(scrcpyAppPackageItem)

        clearScrcpyAppPackageItem.target = self
        clearScrcpyAppPackageItem.action = #selector(clearScrcpyAppPackage)
        scrcpyMenu.addItem(clearScrcpyAppPackageItem)

        scrcpyStopAllItem.target = self
        scrcpyStopAllItem.action = #selector(stopAllScrcpy)
        scrcpyMenu.addItem(scrcpyStopAllItem)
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
        latestSnapshots = snapshots
        statusMenuItem.title = status
        if !statusMenuIsOpen {
            rebuildDevicesMenu(snapshots)
        }

        updateStatusIcon(snapshots: snapshots, status: status, connected: connected)
        statusItem.button?.toolTip = "ADB Bridge: \(status)"
        updateToolMenu(rebuildFeeds: !statusMenuIsOpen)
    }

    func menuWillOpen(_ menu: NSMenu) {
        guard menu === statusItem.menu else { return }
        statusMenuIsOpen = true
        rebuildDevicesMenu(latestSnapshots)
        updateToolMenu()
    }

    func menuDidClose(_ menu: NSMenu) {
        guard menu === statusItem.menu else { return }
        statusMenuIsOpen = false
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

    private func updateToolMenu(rebuildFeeds: Bool = true) {
        scrcpyStatusItem.title = controller.scrcpyStatus()
        scrcpyAppPackageItem.title = controller.scrcpyAppPackage.isEmpty
            ? "Set isolated app package…"
            : "Isolated app: \(controller.scrcpyAppPackage)"
        clearScrcpyAppPackageItem.isEnabled = !controller.scrcpyAppPackage.isEmpty
        scrcpyParametersItem.title = controller.scrcpyParameters.isEmpty
            ? "Set scrcpy command parameters…"
            : "Edit scrcpy command parameters…"
        adbBinaryItem.title = "ADB binary… (\(shortPath(controller.adbStatus())))"
        defaultADBItem.isEnabled = controller.adbOverridePath != nil
        if rebuildFeeds {
            rebuildScrcpyFeedsMenu()
        }
    }

    private func rebuildScrcpyFeedsMenu() {
        let feeds = controller.scrcpyFeedStatuses()
        let submenu = NSMenu()
        if feeds.isEmpty {
            let item = NSMenuItem(title: "No active scrcpy feeds", action: nil, keyEquivalent: "")
            item.isEnabled = false
            submenu.addItem(item)
            scrcpyFeedsItem.title = "Active scrcpy feeds (none)"
        } else {
            for feed in feeds {
                let transport = feed.wireless ? "Wireless" : "USB"
                let state = feed.running ? "Running" : "Stopped"
                let item = NSMenuItem(
                    title: "\(feed.deviceLabel) — \(feed.mode.title) • \(transport) • \(state)",
                    action: nil,
                    keyEquivalent: ""
                )
                item.isEnabled = false
                submenu.addItem(item)
            }
            let runningCount = feeds.filter(\.running).count
            scrcpyFeedsItem.title = "Active scrcpy feeds (\(runningCount))"
        }
        scrcpyFeedsItem.submenu = submenu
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
        devicesMenuItem.title = devices.isEmpty ? "Devices" : "Devices (\(devices.count))"
        let submenu = NSMenu()
        if devices.isEmpty {
            let empty = NSMenuItem(title: "Connect a phone by USB to begin", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            submenu.addItem(empty)
        } else {
            for device in devices {
                let item = NSMenuItem(title: deviceMenuTitle(device), action: nil, keyEquivalent: "")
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

        let streamItem = NSMenuItem(title: "Scrcpy", action: nil, keyEquivalent: "")
        streamItem.submenu = scrcpySubmenu(for: device)
        menu.addItem(streamItem)
        menu.addItem(.separator())
        menu.addItem(actionItem("Disconnect network connection", selector: #selector(disconnectDevice(_:)), identity: device.identity))
        menu.addItem(actionItem("Remove saved device", selector: #selector(removeDevice(_:)), identity: device.identity))
        return menu
    }

    private func scrcpySubmenu(for device: DeviceSnapshot) -> NSMenu {
        let streamMenu = NSMenu()
        let hasUSB = device.transports.contains { $0.kind == .usb }
        let hasWireless = device.transports.contains { $0.kind == .legacy || $0.kind == .secure }

        let windowItem = NSMenuItem(title: "Open device window", action: nil, keyEquivalent: "")
        let windowMenu = NSMenu()
        addScrcpyWindowActions(
            to: windowMenu,
            device: device,
            hasUSB: hasUSB,
            hasWireless: hasWireless
        )
        windowItem.submenu = windowMenu
        streamMenu.addItem(windowItem)

        let cameraSourceItem = NSMenuItem(
            title: "Camera source: \(cameraSourceTitle(controller.scrcpyCameraSource(for: device.identity)))",
            action: nil,
            keyEquivalent: ""
        )
        cameraSourceItem.submenu = cameraSourceMenu(for: device)
        streamMenu.addItem(cameraSourceItem)

        let flashItem = NSMenuItem(
            title: "Camera flash: \(controller.scrcpyCameraTorchEnabled(for: device.identity) ? "On" : "Off")",
            action: nil,
            keyEquivalent: ""
        )
        flashItem.submenu = cameraFlashMenu(for: device)
        streamMenu.addItem(flashItem)

        let rotationItem = NSMenuItem(title: "Feed rotation", action: nil, keyEquivalent: "")
        rotationItem.submenu = rotationMenu(for: device, hasUSB: hasUSB, hasWireless: hasWireless)
        streamMenu.addItem(rotationItem)

        let audioItem = NSMenuItem(title: "Feed audio", action: nil, keyEquivalent: "")
        audioItem.submenu = audioMenu(for: device, hasUSB: hasUSB, hasWireless: hasWireless)
        streamMenu.addItem(audioItem)

        let listItem = actionItem(
            "List cameras on this device…",
            selector: #selector(listCameras(_:)),
            identity: device.identity
        )
        listItem.isEnabled = controller.scrcpyIsAvailable()
        streamMenu.addItem(listItem)

        streamMenu.addItem(.separator())
        let obsWindowItem = NSMenuItem(title: "OBS: capture the scrcpy window on macOS", action: nil, keyEquivalent: "")
        obsWindowItem.isEnabled = false
        streamMenu.addItem(obsWindowItem)

        let obsNoWindowItem = NSMenuItem(title: "OBS feed without window — Linux/V4L2 only", action: nil, keyEquivalent: "")
        obsNoWindowItem.isEnabled = false
        streamMenu.addItem(obsNoWindowItem)

        streamMenu.addItem(.separator())
        streamMenu.addItem(actionItem("Stop scrcpy for this device", selector: #selector(stopScrcpy(_:)), identity: device.identity))
        return streamMenu
    }

    private func cameraFlashMenu(for device: DeviceSnapshot) -> NSMenu {
        let menu = NSMenu()
        let enabled = controller.scrcpyCameraTorchEnabled(for: device.identity)
        for value in [false, true] {
            let item = NSMenuItem(
                title: value ? "On (torch at camera start)" : "Off (default)",
                action: #selector(selectCameraFlash(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = ScrcpyCameraTorchRequest(identity: device.identity, enabled: value)
            item.state = value == enabled ? .on : .off
            menu.addItem(item)
        }
        return menu
    }

    private func audioMenu(for device: DeviceSnapshot, hasUSB: Bool, hasWireless: Bool) -> NSMenu {
        let menu = NSMenu()
        for mode in ScrcpyMode.allCases {
            if hasUSB {
                addAudioItem(
                    title: "\(mode.title) — USB",
                    identity: device.identity,
                    mode: mode,
                    wireless: false,
                    to: menu
                )
            }
            if hasWireless {
                addAudioItem(
                    title: "\(mode.title) — Wireless",
                    identity: device.identity,
                    mode: mode,
                    wireless: true,
                    to: menu
                )
            }
        }
        if menu.items.isEmpty {
            let item = NSMenuItem(title: "Connect this device first", action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }
        return menu
    }

    private func addAudioItem(
        title: String,
        identity: String,
        mode: ScrcpyMode,
        wireless: Bool,
        to menu: NSMenu
    ) {
        let muted = controller.scrcpyAudioIsMuted(for: identity, mode: mode, wireless: wireless)
        let item = NSMenuItem(
            title: "\(title): \(muted ? "Muted" : "On")",
            action: nil,
            keyEquivalent: ""
        )
        let submenu = NSMenu()
        for value in [false, true] {
            let choice = NSMenuItem(title: value ? "Muted" : "On", action: #selector(selectAudioMute(_:)), keyEquivalent: "")
            choice.target = self
            choice.representedObject = ScrcpyAudioRequest(
                identity: identity,
                mode: mode,
                wireless: wireless,
                muted: value
            )
            choice.state = value == muted ? .on : .off
            submenu.addItem(choice)
        }
        item.submenu = submenu
        menu.addItem(item)
    }

    private func rotationMenu(for device: DeviceSnapshot, hasUSB: Bool, hasWireless: Bool) -> NSMenu {
        let menu = NSMenu()
        for mode in ScrcpyMode.allCases {
            if hasUSB {
                addRotationItem(
                    title: "\(mode.title) — USB",
                    identity: device.identity,
                    mode: mode,
                    wireless: false,
                    to: menu
                )
            }
            if hasWireless {
                addRotationItem(
                    title: "\(mode.title) — Wireless",
                    identity: device.identity,
                    mode: mode,
                    wireless: true,
                    to: menu
                )
            }
        }
        if menu.items.isEmpty {
            let item = NSMenuItem(title: "Connect this device first", action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }
        return menu
    }

    private func addRotationItem(
        title: String,
        identity: String,
        mode: ScrcpyMode,
        wireless: Bool,
        to menu: NSMenu
    ) {
        let selectedRotation = controller.scrcpyRotation(for: identity, mode: mode, wireless: wireless)
        let item = NSMenuItem(
            title: "\(title): \(rotationTitle(selectedRotation))",
            action: nil,
            keyEquivalent: ""
        )
        let submenu = NSMenu()
        for rotation in ["0", "90", "180", "270"] {
            let choice = NSMenuItem(title: rotationTitle(rotation), action: #selector(selectRotation(_:)), keyEquivalent: "")
            choice.target = self
            choice.representedObject = ScrcpyRotationRequest(
                identity: identity,
                mode: mode,
                wireless: wireless,
                rotation: rotation
            )
            choice.state = rotation == selectedRotation ? .on : .off
            submenu.addItem(choice)
        }
        item.submenu = submenu
        menu.addItem(item)
    }

    private func rotationTitle(_ rotation: String) -> String {
        switch rotation {
        case "90": return "90°"
        case "180": return "180°"
        case "270": return "270°"
        default: return "0° (default)"
        }
    }

    private func addScrcpyWindowActions(
        to menu: NSMenu,
        device: DeviceSnapshot,
        hasUSB: Bool,
        hasWireless: Bool
    ) {
        for mode in ScrcpyMode.allCases {
            let usbItem = scrcpyActionItem(
                "\(mode.title) — USB",
                request: ScrcpyLaunchRequest(identity: device.identity, mode: mode, wireless: false)
            )
            usbItem.isEnabled = hasUSB
            menu.addItem(usbItem)

            let wirelessItem = scrcpyActionItem(
                "\(mode.title) — Wireless",
                request: ScrcpyLaunchRequest(identity: device.identity, mode: mode, wireless: true)
            )
            wirelessItem.isEnabled = hasWireless
            menu.addItem(wirelessItem)
        }
    }

    private func actionItem(_ title: String, selector: Selector, identity: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
        item.target = self
        item.representedObject = identity
        return item
    }

    private func scrcpyActionItem(_ title: String, request: ScrcpyLaunchRequest) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(launchScrcpy(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = request
        return item
    }

    private func cameraSourceMenu(for device: DeviceSnapshot) -> NSMenu {
        let menu = NSMenu()
        addCameraSourceItem(
            "Default camera selection",
            source: ScrcpyCameraSource.automatic,
            identity: device.identity,
            to: menu
        )
        addCameraSourceItem(
            "Front-facing camera",
            source: ScrcpyCameraSource.front,
            identity: device.identity,
            to: menu
        )
        addCameraSourceItem(
            "Back-facing camera",
            source: ScrcpyCameraSource.back,
            identity: device.identity,
            to: menu
        )
        addCameraSourceItem(
            "External camera",
            source: ScrcpyCameraSource.external,
            identity: device.identity,
            to: menu
        )
        menu.addItem(.separator())

        let cameraIDItem = NSMenuItem(title: "Choose camera ID…", action: #selector(chooseCameraID(_:)), keyEquivalent: "")
        cameraIDItem.target = self
        cameraIDItem.representedObject = device.identity
        menu.addItem(cameraIDItem)
        let selectedSource = controller.scrcpyCameraSource(for: device.identity)
        for item in menu.items {
            guard let request = item.representedObject as? ScrcpyCameraSourceRequest else { continue }
            item.state = request.source == selectedSource ? .on : .off
        }
        return menu
    }

    private func addCameraSourceItem(_ title: String, source: String, identity: String, to menu: NSMenu) {
        let item = NSMenuItem(title: title, action: #selector(selectCameraSource(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = ScrcpyCameraSourceRequest(identity: identity, source: source)
        menu.addItem(item)
    }

    private func cameraSourceTitle(_ source: String) -> String {
        switch source {
        case ScrcpyCameraSource.front: return "Front-facing"
        case ScrcpyCameraSource.back: return "Back-facing"
        case ScrcpyCameraSource.external: return "External"
        case let value where value.hasPrefix("id:"):
            return "Camera ID \(value.dropFirst(3))"
        default: return "Default"
        }
    }

    private func connectionSummary(_ device: DeviceSnapshot) -> String {
        let connected = device.transports.filter(\.connected).map { $0.kind.title }
        return connected.isEmpty ? "Not connected" : connected.joined(separator: ", ")
    }

    private func deviceMenuTitle(_ device: DeviceSnapshot) -> String {
        let name = device.displayName
        let identifier = device.serial
        let deviceLabel = identifier.isEmpty || identifier == name ? name : "\(name) • \(identifier)"
        return "\(deviceLabel) — \(connectionSummary(device))"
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

    @objc private func launchScrcpy(_ sender: NSMenuItem) {
        guard let request = sender.representedObject as? ScrcpyLaunchRequest else { return }
        if request.mode == .app && controller.scrcpyAppPackage.isEmpty {
            guard promptForScrcpyAppPackage() else { return }
        }
        controller.launchScrcpy(mode: request.mode, wireless: request.wireless, identity: request.identity)
    }

    @objc private func stopScrcpy(_ sender: NSMenuItem) {
        guard let identity = sender.representedObject as? String else { return }
        controller.stopScrcpy(identity: identity)
    }

    @objc private func stopAllScrcpy() {
        controller.stopAllScrcpy()
    }

    @objc private func setScrcpyAppPackage() {
        _ = promptForScrcpyAppPackage()
    }

    @objc private func clearScrcpyAppPackage() {
        controller.clearScrcpyAppPackage()
        updateToolMenu()
    }

    @objc private func selectCameraSource(_ sender: NSMenuItem) {
        guard let request = sender.representedObject as? ScrcpyCameraSourceRequest else { return }
        controller.setScrcpyCameraSource(request.source, for: request.identity)
    }

    @objc private func selectCameraFlash(_ sender: NSMenuItem) {
        guard let request = sender.representedObject as? ScrcpyCameraTorchRequest else { return }
        controller.setScrcpyCameraTorchEnabled(request.enabled, for: request.identity)
    }

    @objc private func selectAudioMute(_ sender: NSMenuItem) {
        guard let request = sender.representedObject as? ScrcpyAudioRequest else { return }
        controller.setScrcpyAudioMuted(
            request.muted,
            identity: request.identity,
            mode: request.mode,
            wireless: request.wireless
        )
    }

    @objc private func selectRotation(_ sender: NSMenuItem) {
        guard let request = sender.representedObject as? ScrcpyRotationRequest else { return }
        controller.setScrcpyRotation(
            request.rotation,
            identity: request.identity,
            mode: request.mode,
            wireless: request.wireless
        )
    }

    @objc private func chooseCameraID(_ sender: NSMenuItem) {
        guard let identity = sender.representedObject as? String else { return }
        let alert = NSAlert()
        alert.messageText = "Camera ID"
        alert.informativeText = "Enter one of the camera IDs shown by ‘List cameras on this device…’, for example 0 or 1."

        let currentSource = controller.scrcpyCameraSource(for: identity)
        let current = currentSource.hasPrefix("id:")
            ? String(currentSource.dropFirst(3))
            : ""
        let field = NSTextField(string: current)
        field.frame = NSRect(x: 0, y: 0, width: 360, height: 26)
        field.placeholderString = "0"
        alert.accessoryView = field
        alert.addButton(withTitle: "Use camera ID")
        alert.addButton(withTitle: "Cancel")

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let cameraID = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cameraID.isEmpty, !cameraID.contains(where: { $0.isWhitespace }) else { return }
        controller.setScrcpyCameraSource("id:\(cameraID)", for: identity)
    }

    @objc private func listCameras(_ sender: NSMenuItem) {
        guard let identity = sender.representedObject as? String else { return }
        controller.listScrcpyCameras(identity: identity) { [weak self] output in
            guard self != nil else { return }
            let alert = NSAlert()
            alert.messageText = "Available cameras"
            alert.informativeText = "Choose a source from this device's Camera → Camera source submenu, or use one of these IDs with Choose camera ID…"

            let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 520, height: 240))
            textView.string = output
            textView.isEditable = false
            textView.isSelectable = true
            textView.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
            alert.accessoryView = textView
            alert.addButton(withTitle: "OK")
            alert.runModal()
        }
    }

    private func promptForScrcpyAppPackage() -> Bool {
        let alert = NSAlert()
        alert.messageText = "Isolated app package"
        alert.informativeText = "Enter the Android package name to start in its own scrcpy display, for example com.example.app. Leave it empty to clear the saved package."

        let field = NSTextField(string: controller.scrcpyAppPackage)
        field.frame = NSRect(x: 0, y: 0, width: 420, height: 26)
        field.placeholderString = "com.example.app"
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")

        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        let package = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !package.contains(where: { $0.isWhitespace }) else { return false }
        controller.setScrcpyAppPackage(package)
        updateToolMenu()
        return true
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
