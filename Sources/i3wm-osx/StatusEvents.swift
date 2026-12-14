import AudioToolbox
import CoreAudio
import Foundation
import IOKit.ps
import Network

enum StatusEventKind: String, Equatable {
    case battery
    case wifi
    case volume
}

struct BatterySnapshot: Equatable {
    var powerSource: String
    var isCharging: Bool
    var isCharged: Bool
    var capacity: Int?
}

struct NetworkPathSnapshot: Equatable {
    var status: NWPath.Status
    var interfaces: [String]
    var gateways: [String]
}

final class StatusEventMonitor {
    private let onEvent: (StatusEventKind) -> Void
    private let audioQueue = DispatchQueue(label: "i3wm-osx.status-events.audio", qos: .utility)
    private let audioQueueKey = DispatchSpecificKey<UInt8>()
    private let networkQueue = DispatchQueue(label: "i3wm-osx.status-events.net", qos: .utility)

    private var started = false
    private var powerSourceRunLoopSource: CFRunLoopSource?
    private var lastBattery: BatterySnapshot?
    private var pathMonitor: NWPathMonitor?
    private var lastNetworkPath: NetworkPathSnapshot?
    private var observedOutputDeviceID = AudioObjectID(kAudioObjectUnknown)
    private var attachedDeviceAddresses: [AudioObjectPropertyAddress] = []
    private var defaultDeviceListenerBlock: AudioObjectPropertyListenerBlock?
    private var deviceListenerBlock: AudioObjectPropertyListenerBlock?

    private static let defaultOutputAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )

    private static let outputDeviceAddresses: [AudioObjectPropertyAddress] = [
        AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementWildcard
        ),
        AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementWildcard
        ),
        AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        ),
    ]

    init(onEvent: @escaping (StatusEventKind) -> Void) {
        self.onEvent = onEvent
        audioQueue.setSpecific(key: audioQueueKey, value: 1)
    }

    deinit {
        stop()
    }

    func start() {
        guard !started else { return }
        started = true
        startPowerSourceMonitor()
        startNetworkMonitor()
        startAudioMonitor()
    }

    func stop() {
        guard started else { return }
        started = false
        stopPowerSourceMonitor()
        stopNetworkMonitor()
        stopAudioMonitor()
    }

    static func readBatterySnapshot() -> BatterySnapshot? {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] else {
            return nil
        }
        let descriptions = list.compactMap { source in
            IOPSGetPowerSourceDescription(blob, source)?.takeUnretainedValue() as? [String: Any]
        }
        guard !descriptions.isEmpty else { return nil }
        let chosen = descriptions.first { ($0[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType } ?? descriptions[0]
        return BatterySnapshot(
            powerSource: chosen[kIOPSPowerSourceStateKey] as? String ?? "",
            isCharging: chosen[kIOPSIsChargingKey] as? Bool ?? false,
            isCharged: chosen[kIOPSIsChargedKey] as? Bool ?? false,
            capacity: chosen[kIOPSCurrentCapacityKey] as? Int
        )
    }

    static func shouldEmitBatteryEvent(previous: BatterySnapshot?, current: BatterySnapshot?) -> Bool {
        if previous == nil && current == nil { return true }
        return previous != current
    }

    private static let powerSourceCallback: IOPowerSourceCallbackType = { context in
        guard let context else { return }
        let monitor = Unmanaged<StatusEventMonitor>.fromOpaque(context).takeUnretainedValue()
        monitor.handlePowerSourceChanged()
    }

    private func startPowerSourceMonitor() {
        lastBattery = Self.readBatterySnapshot()
        let context = Unmanaged.passUnretained(self).toOpaque()
        guard let source = IOPSNotificationCreateRunLoopSource(Self.powerSourceCallback, context)?.takeRetainedValue() else {
            return
        }
        powerSourceRunLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    }

    private func stopPowerSourceMonitor() {
        guard let source = powerSourceRunLoopSource else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        CFRunLoopSourceInvalidate(source)
        powerSourceRunLoopSource = nil
    }

    private func handlePowerSourceChanged() {
        guard started else { return }
        let current = Self.readBatterySnapshot()
        guard Self.shouldEmitBatteryEvent(previous: lastBattery, current: current) else { return }
        lastBattery = current
        onEvent(.battery)
    }

    private func startNetworkMonitor() {
        lastNetworkPath = nil
        let monitor = NWPathMonitor(requiredInterfaceType: .wifi)
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let snap = NetworkPathSnapshot(
                status: path.status,
                interfaces: path.availableInterfaces.map(\.name).sorted(),
                gateways: path.gateways.map { "\($0)" }.sorted()
            )
            guard let previous = self.lastNetworkPath else {
                self.lastNetworkPath = snap
                return
            }
            guard snap != previous else { return }
            self.lastNetworkPath = snap
            self.onEvent(.wifi)
        }
        pathMonitor = monitor
        monitor.start(queue: networkQueue)
    }

    private func stopNetworkMonitor() {
        pathMonitor?.cancel()
        pathMonitor = nil
    }

    private func onAudioQueueSync(_ body: () -> Void) {
        if DispatchQueue.getSpecific(key: audioQueueKey) != nil {
            body()
        } else {
            audioQueue.sync(execute: body)
        }
    }

    private func startAudioMonitor() {
        onAudioQueueSync {
            let defaultBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                self?.handleDefaultOutputDeviceChanged()
            }
            let deviceBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                self?.onEvent(.volume)
            }
            defaultDeviceListenerBlock = defaultBlock
            deviceListenerBlock = deviceBlock

            var addr = Self.defaultOutputAddress
            AudioObjectAddPropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &addr,
                audioQueue,
                defaultBlock
            )
            rebindOutputDeviceListenersOnAudioQueue()
        }
    }

    private func stopAudioMonitor() {
        onAudioQueueSync {
            detachDeviceListenersOnAudioQueue()
            if let defaultBlock = defaultDeviceListenerBlock {
                var addr = Self.defaultOutputAddress
                AudioObjectRemovePropertyListenerBlock(
                    AudioObjectID(kAudioObjectSystemObject),
                    &addr,
                    audioQueue,
                    defaultBlock
                )
            }
            defaultDeviceListenerBlock = nil
            deviceListenerBlock = nil
        }
    }

    private func handleDefaultOutputDeviceChanged() {
        rebindOutputDeviceListenersOnAudioQueue()
        onEvent(.volume)
    }

    private func rebindOutputDeviceListenersOnAudioQueue() {
        detachDeviceListenersOnAudioQueue()
        guard let deviceID = Self.defaultOutputDeviceID(), let block = deviceListenerBlock else { return }
        observedOutputDeviceID = deviceID
        for addr in Self.outputDeviceAddresses {
            var copy = addr
            guard AudioObjectHasProperty(deviceID, &copy) else { continue }
            let status = AudioObjectAddPropertyListenerBlock(deviceID, &copy, audioQueue, block)
            if status == noErr {
                attachedDeviceAddresses.append(addr)
            }
        }
    }

    private func detachDeviceListenersOnAudioQueue() {
        if observedOutputDeviceID != AudioObjectID(kAudioObjectUnknown), let block = deviceListenerBlock {
            for addr in attachedDeviceAddresses {
                var copy = addr
                AudioObjectRemovePropertyListenerBlock(observedOutputDeviceID, &copy, audioQueue, block)
            }
        }
        attachedDeviceAddresses.removeAll()
        observedOutputDeviceID = AudioObjectID(kAudioObjectUnknown)
    }

    private static func defaultOutputDeviceID() -> AudioObjectID? {
        var addr = defaultOutputAddress
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            &size,
            &deviceID
        )
        guard status == noErr, deviceID != AudioObjectID(kAudioObjectUnknown) else { return nil }
        return deviceID
    }
}
