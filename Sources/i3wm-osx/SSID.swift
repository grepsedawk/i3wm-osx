import CoreLocation
import CoreWLAN
import Foundation

/// Polls the current Wi-Fi SSID and writes it to a file for the status bar
/// to read. macOS Sequoia (15+) redacts SSIDs from every non-privileged
/// command-line tool; the only way to read the real SSID is via CoreWLAN
/// from a process that has been granted Location Services.
final class SSIDProvider: NSObject, CLLocationManagerDelegate, CWEventDelegate {
    private let locationManager = CLLocationManager()
    private let queue = DispatchQueue(label: "i3wm-osx.ssid", qos: .utility)
    private var timer: DispatchSourceTimer?
    private let outputPath: String
    var onWiFiChange: (() -> Void)?

    override init() {
        let uid = getuid()
        self.outputPath = "/tmp/i3wm-osx-ssid.\(uid)"
        super.init()
        locationManager.delegate = self
    }

    deinit {
        stop()
    }

    func start() {
        stop()
        locationManager.requestWhenInUseAuthorization()

        let client = CWWiFiClient.shared()
        client.delegate = self
        for event: CWEventType in [.ssidDidChange, .linkDidChange, .powerDidChange] {
            _ = try? client.startMonitoringEvent(with: event)
        }

        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 1, repeating: 15)
        t.setEventHandler { [weak self] in self?.refreshSync() }
        t.resume()
        timer = t
    }

    func stop() {
        timer?.cancel()
        timer = nil
        let client = CWWiFiClient.shared()
        _ = try? client.stopMonitoringAllEvents()
        if client.delegate === self {
            client.delegate = nil
        }
    }

    func refreshNow(completion: (() -> Void)? = nil) {
        queue.async { [weak self] in
            self?.refreshSync()
            completion?()
        }
    }

    private func refreshSync() {
        let iface = CWWiFiClient.shared().interface()
        let ssid = iface?.ssid() ?? ""
        let bssid = iface?.bssid() ?? ""
        // iPhones' Personal Hotspot AP advertises a locally-administered MAC
        // (the second-least-significant bit of the first octet is set).
        // Regular routers use OUI-assigned MACs with that bit clear.
        let isHotspot: Bool = {
            guard let firstOctet = bssid.split(separator: ":").first,
                  let byte = UInt8(firstOctet, radix: 16) else { return false }
            return (byte & 0x02) != 0
        }()
        let payload = "\(ssid)\t\(isHotspot ? "hotspot" : "wifi")\n"
        let tmp = outputPath + ".tmp"
        try? payload.write(toFile: tmp, atomically: true, encoding: .utf8)
        _ = try? FileManager.default.replaceItemAt(
            URL(fileURLWithPath: outputPath),
            withItemAt: URL(fileURLWithPath: tmp))
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        refreshNow()
    }

    func ssidDidChangeForWiFiInterface(withName interfaceName: String) {
        refreshNow { [weak self] in self?.onWiFiChange?() }
    }

    func linkDidChangeForWiFiInterface(withName interfaceName: String) {
        refreshNow { [weak self] in self?.onWiFiChange?() }
    }

    func powerStateDidChangeForWiFiInterface(withName interfaceName: String) {
        refreshNow { [weak self] in self?.onWiFiChange?() }
    }
}
