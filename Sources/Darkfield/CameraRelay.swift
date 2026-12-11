import AppKit
import CoreMediaIO
import DarkfieldCore
import os
import SystemExtensions

/// darkfield's side of Darkfield Camera: activates the camera extension, writes processed frames
/// into its sink stream, and reports whether any app is streaming from it.
@MainActor
final class CameraRelay: NSObject, ObservableObject {
    typealias State = ExtensionActivation.State

    @Published private(set) var state: State = .activating
    private var activation = ExtensionActivation(
        version: CameraRelay.extensionVersion,
        relaunchedVersion: UserDefaults.standard.string(forKey: CameraRelay.relaunchedKey),
        repairedVersion: UserDefaults.standard.string(forKey: CameraRelay.repairedKey))
    /// True while some app streams from Darkfield Camera.
    var onClientStreaming: ((Bool) -> Void)?

    static let extensionID = "com.lockyc.darkfield.camera"
    private let sink = Sink()
    private var device: CMIOObjectID?
    private var sourceStream: CMIOObjectID?
    private var sinkStream: CMIOObjectID?

    func activate() {
        let embedded = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Library/SystemExtensions/\(Self.extensionID).systemextension")
        guard FileManager.default.fileExists(atPath: embedded.path) else {
            state = .notInThisBuild
            return
        }
        submitActivation()
        watchDevices()
    }

    private func submitActivation() {
        let request = OSSystemExtensionRequest.activationRequest(forExtensionWithIdentifier: Self.extensionID, queue: .main)
        request.delegate = self
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    /// Called on the capture queue with each processed frame.
    nonisolated func send(_ frame: CMSampleBuffer) { sink.enqueue(frame) }

    /// Opens Login Items & Extensions scrolled to its Extensions section, where the Camera
    /// Extensions row's ⓘ holds the toggle. Without the anchor the pane opens at the top, above
    /// every login and background item.
    func openApprovalSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension?ExtensionItems")!)
    }

    // MARK: CoreMediaIO

    /// The device list's listener reports the device going away, so the sink closes with it.
    private func watchDevices() {
        var address = Self.address(kCMIOHardwarePropertyDevices)
        CMIOObjectAddPropertyListenerBlock(CMIOObjectID(kCMIOObjectSystemObject), &address, .main) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.connect() }
        }
        connect()
    }

    private static let relaunchedKey = "cameraRelaunchedForExtension"
    private static let repairedKey = "cameraRepairedExtension"

    private static var extensionVersion: String {
        Bundle(url: Bundle.main.bundleURL
            .appendingPathComponent("Contents/Library/SystemExtensions/\(extensionID).systemextension"))?
            .infoDictionary?["CFBundleVersion"] as? String ?? "?"
    }

    /// Hands `event` to `ExtensionActivation`, persists its once-per-version guards, then carries
    /// out what it decided. The guards are written before a relaunch ends this process.
    private func feed(_ event: ExtensionActivation.Event) {
        let action = activation.handle(event)
        state = activation.state
        let defaults = UserDefaults.standard
        defaults.set(activation.relaunchedVersion, forKey: Self.relaunchedKey)
        defaults.set(activation.repairedVersion, forKey: Self.repairedKey)
        let version = activation.version
        switch action {
        case .none:
            if event == .unseenTimeout, state == .needsRestart {
                CameraController.log.error("relay: device not visible after reactivating \(version, privacy: .public)")
            }
        case .relaunch:
            Self.relaunch("to see extension \(version)")
        case .deactivate:
            CameraController.log.error("relay: device not visible after relaunching for \(version, privacy: .public); reactivating")
            let request = OSSystemExtensionRequest.deactivationRequest(forExtensionWithIdentifier: Self.extensionID, queue: .main)
            request.delegate = self
            OSSystemExtensionManager.shared.submitRequest(request)
        case .reactivate:
            CameraController.log.info("relay: deactivated for repair; reactivating")
            submitActivation()
        case .awaitDevice:
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                MainActor.assumeIsolated { self?.feed(.unseenTimeout) }
            }
        }
    }

    private static func relaunch(_ reason: String) {
        CameraController.log.info("relay: relaunching \(reason, privacy: .public)")
        let reopen = Process()
        reopen.executableURL = URL(fileURLWithPath: "/bin/sh")
        reopen.arguments = ["-c", "sleep 1; /usr/bin/open \"$0\"", Bundle.main.bundlePath]
        try? reopen.run()
        NSApp.terminate(nil)
    }

    private func connect() {
        let found = Self.objects(CMIOObjectID(kCMIOObjectSystemObject), kCMIOHardwarePropertyDevices)
            .first { Self.string($0, kCMIODevicePropertyDeviceUID) == CameraIDs.device.uuidString }
        guard let found else {
            if device != nil {
                CameraController.log.info("relay: device gone")
                // No device, no client streaming from it: readClients can't report the stop now.
                onClientStreaming?(false)
            }
            device = nil
            sourceStream = nil
            sinkStream = nil
            sink.close()
            feed(.deviceGone)
            return
        }
        guard found != device else { return }
        device = found
        let streams = Self.objects(found, kCMIODevicePropertyStreams)
        guard let sinkStream = streams.first(where: { Self.string($0, kCMIOObjectPropertyName) == CameraIDs.sinkStreamName }),
              let source = streams.first(where: { $0 != sinkStream }) else {
            feed(.deviceUnusable("Darkfield Camera is missing a stream"))
            return
        }
        feed(.deviceSeen)
        sink.close()
        sourceStream = source
        self.sinkStream = sinkStream
        var address = CMIOObjectPropertyAddress(mSelector: CameraIDs.clientsSelector,
                                                mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
                                                mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        CMIOObjectAddPropertyListenerBlock(source, &address, .main) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.readClients() }
        }
        readClients()
        CameraController.log.info("relay: connected")
    }

    /// The sink is open only while an app streams from Darkfield Camera: while it is open the
    /// extension polls it for frames, which costs CPU however idle the camera is.
    private func readClients() {
        guard let device, let sourceStream, let sinkStream else { return }
        var address = CMIOObjectPropertyAddress(mSelector: CameraIDs.clientsSelector,
                                                mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
                                                mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        var value: Unmanaged<CFString>?
        var used: UInt32 = 0
        let status = withUnsafeMutablePointer(to: &value) {
            CMIOObjectGetPropertyData(sourceStream, &address, 0, nil, UInt32(MemoryLayout<CFString?>.size), &used, $0)
        }
        let streaming = status == noErr && (value?.takeRetainedValue() as String?) == "1"
        CameraController.log.info("relay: clients streaming=\(streaming)")
        if streaming { sink.open(device: device, stream: sinkStream) } else { sink.close() }
        onClientStreaming?(streaming)
    }

    private static func address(_ selector: Int) -> CMIOObjectPropertyAddress {
        CMIOObjectPropertyAddress(mSelector: CMIOObjectPropertySelector(selector),
                                  mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
                                  mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
    }

    private static func objects(_ owner: CMIOObjectID, _ selector: Int) -> [CMIOObjectID] {
        var address = address(selector)
        var size: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(owner, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [CMIOObjectID](repeating: 0, count: Int(size) / MemoryLayout<CMIOObjectID>.size)
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(owner, &address, 0, nil, size, &used, &ids) == noErr else { return [] }
        return ids
    }

    private static func string(_ object: CMIOObjectID, _ selector: Int) -> String? {
        var address = address(selector)
        var value: Unmanaged<CFString>?
        var used: UInt32 = 0
        let status = withUnsafeMutablePointer(to: &value) {
            CMIOObjectGetPropertyData(object, &address, 0, nil, UInt32(MemoryLayout<CFString?>.size), &used, $0)
        }
        guard status == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }
}

extension CameraRelay: OSSystemExtensionRequestDelegate {
    nonisolated func request(_ request: OSSystemExtensionRequest,
                             actionForReplacingExtension existing: OSSystemExtensionProperties,
                             withExtension ext: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction {
        .replace
    }

    nonisolated func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        MainActor.assumeIsolated { feed(.needsApproval) }
    }

    nonisolated func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        MainActor.assumeIsolated {
            connect()
            feed(.activationFinished)
        }
    }

    nonisolated func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        MainActor.assumeIsolated {
            CameraController.log.error("relay: activation failed: \(String(describing: error), privacy: .public)")
            feed(.failed(error.localizedDescription))
        }
    }
}

/// The sink stream's buffer queue, filled from the capture queue.
private final class Sink: @unchecked Sendable {
    private let lock = NSLock()
    private var queue: CMSimpleQueue?
    private var device: CMIOObjectID = 0
    private var stream: CMIOObjectID = 0

    /// Opening the stream that is already open does nothing.
    func open(device: CMIOObjectID, stream: CMIOObjectID) {
        if lock.withLock({ queue != nil && self.device == device && self.stream == stream }) { return }
        close()
        var q: Unmanaged<CMSimpleQueue>?
        let copied = CMIOStreamCopyBufferQueue(stream, { _, _, _ in }, nil, &q)
        guard copied == noErr, let q else {
            CameraController.log.error("relay: sink queue failed: \(copied)")
            return
        }
        lock.withLock {
            queue = q.takeRetainedValue()
            self.device = device
            self.stream = stream
        }
        let started = CMIODeviceStartStream(device, stream)
        CameraController.log.info("relay: sink started=\(started)")
    }

    private var sent = 0
    private var dropped = 0

    func close() {
        let (device, stream, open) = lock.withLock { () -> (CMIOObjectID, CMIOObjectID, Bool) in
            defer { queue = nil }
            return (self.device, self.stream, queue != nil)
        }
        if open { CMIODeviceStopStream(device, stream) }
    }

    func enqueue(_ frame: CMSampleBuffer) {
        lock.withLock {
            guard let queue else { return }
            if CMSimpleQueueGetCount(queue) < CMSimpleQueueGetCapacity(queue) {
                CMSimpleQueueEnqueue(queue, element: Unmanaged.passRetained(frame).toOpaque())
                sent += 1
            } else {
                dropped += 1
            }
            if (sent + dropped) % 90 == 0 {
                CameraController.log.info("relay: sink sent=\(self.sent) dropped=\(self.dropped) capacity=\(CMSimpleQueueGetCapacity(queue))")
            }
        }
    }
}
