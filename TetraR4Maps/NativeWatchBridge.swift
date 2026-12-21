import Foundation
import Combine
import SwiftUI
import WebKit
import CoreBluetooth
import CoreLocation
import UIKit

final class NativeWatchBridge: NSObject, ObservableObject {
    weak var webView: WKWebView?

    private var central: CBCentralManager!
    private var watchPeripheral: CBPeripheral?
    private var writeChar34F1: CBCharacteristic?

    private let locationManager = CLLocationManager()
    private var isWebReady = false
    private var pendingSharedGmap: String?
    private var backgroundNavActive = false

    private let savedUuidKey = "tetra_r4_saved_peripheral_uuid"

    // GloryFitPro / Aolon Tetra R4 GATT UUIDs
    private let svcData56FF = CBUUID(string: "000056FF-0000-1000-8000-00805F9B34FB")
    private let svcCmd55FF  = CBUUID(string: "000055FF-0000-1000-8000-00805F9B34FB")
    private let charWrite34F1 = CBUUID(string: "000034F1-0000-1000-8000-00805F9B34FB")
    private let charRead34F2  = CBUUID(string: "000034F2-0000-1000-8000-00805F9B34FB")
    private let charRead35F2  = CBUUID(string: "000035F2-0000-1000-8000-00805F9B34FB")

    // Standard services exposed by Aolon Tetra R4 when paired with iOS System Bluetooth / GloryFitPro
    private lazy var systemSharedServiceUUIDs: [CBUUID] = [
        svcData56FF,
        svcCmd55FF,
        CBUUID(string: "FEE7"),
        CBUUID(string: "180A"), // Device Information
        CBUUID(string: "180F"), // Battery Service
        CBUUID(string: "1802"), // Immediate Alert
        CBUUID(string: "180D"), // Heart Rate
        CBUUID(string: "1812")  // HID
    ]

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
        setupLocationManager()
    }

    private func setupLocationManager() {
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        locationManager.distanceFilter = 2.0
        locationManager.pausesLocationUpdatesAutomatically = false
        locationManager.activityType = .automotiveNavigation
    }

    func onWebReady() {
        isWebReady = true
        requestLocationPermissions()

        if let p = watchPeripheral, p.state == .connected, writeChar34F1 != nil {
            notifyJsBleState(connected: true, name: p.name ?? "Aolon Tetra R4-822", msg: nil)
        } else {
            autoAttachOrScanWatch()
        }

        if let pending = pendingSharedGmap {
            pendingSharedGmap = nil
            sendSharedDestinationToJs(pending)
        }
    }

    private func requestLocationPermissions() {
        let status = locationManager.authorizationStatus
        if status == .notDetermined {
            locationManager.requestAlwaysAuthorization()
        } else if status == .authorizedWhenInUse {
            locationManager.requestAlwaysAuthorization()
        }
        locationManager.startUpdatingLocation()
        locationManager.startUpdatingHeading()
    }

    func setBackgroundNavigation(active: Bool) {
        backgroundNavActive = active
        if active {
            if let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String],
               modes.contains("location") {
                locationManager.allowsBackgroundLocationUpdates = true
                locationManager.showsBackgroundLocationIndicator = true
            }
            locationManager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
            locationManager.startUpdatingLocation()
            UIApplication.shared.isIdleTimerDisabled = true
        } else {
            locationManager.allowsBackgroundLocationUpdates = false
            locationManager.showsBackgroundLocationIndicator = false
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    /// Core magic: attaches directly to Aolon Tetra R4 ALREADY connected to iOS System Bluetooth / GloryFitPro
    /// WITHOUT unpairing, disconnecting, or showing any picker popup!
    func autoAttachOrScanWatch() {
        guard central.state == .poweredOn else { return }

        if let existing = watchPeripheral, existing.state == .connected, writeChar34F1 != nil {
            notifyJsBleState(connected: true, name: existing.name ?? "Aolon Tetra R4", msg: nil)
            return
        }

        // 1) Try saved UUID from previous session (instant 0.02s attach even while non-advertising!)
        if let uuidStr = UserDefaults.standard.string(forKey: savedUuidKey),
           let uuid = UUID(uuidString: uuidStr) {
            let known = central.retrievePeripherals(withIdentifiers: [uuid])
            if let target = known.first {
                connectToWatchPeripheral(target)
                return
            }
        }

        // 2) Query iOS System Bluetooth multiplexer for already-connected Aolon / Tetra R4 peripherals!
        let sysConnected = central.retrieveConnectedPeripherals(withServices: systemSharedServiceUUIDs)
        if let matched = sysConnected.first(where: { isLikelyTetraWatch($0.name) }) ?? sysConnected.first(where: { _ in sysConnected.count == 1 }) {
            connectToWatchPeripheral(matched)
            // Also scan specifically for 56FF in case multiple BLE accessories (e.g. AirPods) are connected
        }

        let gloryConnected = central.retrieveConnectedPeripherals(withServices: [svcData56FF, svcCmd55FF])
        if let exact = gloryConnected.first {
            connectToWatchPeripheral(exact)
            return
        }

        // 3) Fallback background scan if watch is currently advertising freely
        notifyJsBleState(connected: false, name: nil, msg: "🔎 Đang tự động bắt đồng hồ Aolon Tetra R4...")
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
    }

    private func isLikelyTetraWatch(_ name: String?) -> Bool {
        guard let n = name?.lowercased() else { return false }
        return n.contains("aolon") || n.contains("tetra") || n.contains("r4") || n.contains("hello")
    }

    private func connectToWatchPeripheral(_ peripheral: CBPeripheral) {
        if central.isScanning {
            central.stopScan()
        }
        watchPeripheral = peripheral
        peripheral.delegate = self
        UserDefaults.standard.set(peripheral.identifier.uuidString, forKey: savedUuidKey)
        central.connect(peripheral, options: [
            CBConnectPeripheralOptionNotifyOnDisconnectionKey: true
        ])
    }

    func writeBleBytes(_ bytes: [UInt8]) {
        guard let p = watchPeripheral, p.state == .connected, let ch = writeChar34F1 else {
            autoAttachOrScanWatch()
            return
        }
        let data = Data(bytes)
        let writeType: CBCharacteristicWriteType = ch.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
        p.writeValue(data, for: ch, type: writeType)
    }

    func handleIncomingDeepLink(_ url: URL) {
        var extracted: String? = nil
        if let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let items = comps.queryItems {
            extracted = items.first(where: { ["gmap", "q", "dest", "url"].contains($0.name.lowercased()) })?.value
        }
        if (extracted == nil || extracted?.isEmpty == true) {
            let raw = url.absoluteString
            if let range = raw.range(of: "gmap=") {
                extracted = String(raw[range.upperBound...]).removingPercentEncoding ?? String(raw[range.upperBound...])
            }
        }
        guard let clean = extracted, !clean.isEmpty else { return }
        if isWebReady {
            sendSharedDestinationToJs(clean)
        } else {
            pendingSharedGmap = clean
        }
    }

    private func sendSharedDestinationToJs(_ str: String) {
        let escaped = jsEscape(str)
        evalJs("window.__onNativeIncomingShare && window.__onNativeIncomingShare('\(escaped)');")
    }

    func resolveShortUrl(reqId: Int, urlString: String) {
        guard let url = URL(string: urlString) else {
            sendResolvedUrlToJs(reqId: reqId, finalUrl: "", title: "", contents: "")
            return
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 4.0
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")

        URLSession.shared.dataTask(with: req) { [weak self] data, response, _ in
            let finalUrl = response?.url?.absoluteString ?? urlString
            let html = data.flatMap { String(data: $0.prefix(16000), encoding: .utf8) } ?? ""
            var title = ""
            if let r = html.range(of: "property=\"og:title\" content=\"", options: .caseInsensitive) {
                let tail = html[r.upperBound...]
                if let endQuote = tail.firstIndex(of: "\"") {
                    title = String(tail[..<endQuote]).components(separatedBy: "·").first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                }
            }
            DispatchQueue.main.async {
                self?.sendResolvedUrlToJs(reqId: reqId, finalUrl: finalUrl, title: title, contents: String(html.prefix(6000)))
            }
        }.resume()
    }

    private func sendResolvedUrlToJs(reqId: Int, finalUrl: String, title: String, contents: String) {
        let fEsc = jsEscape(finalUrl)
        let tEsc = jsEscape(title)
        let cEsc = jsEscape(contents)
        evalJs("window.__onNativeUrlResolved && window.__onNativeUrlResolved(\(reqId), '\(fEsc)', '\(tEsc)', '\(cEsc)');")
    }

    private func notifyJsBleState(connected: Bool, name: String?, msg: String?) {
        guard isWebReady else { return }
        let nEsc = jsEscape(name ?? "Aolon Tetra R4-822")
        let mEsc = jsEscape(msg ?? "")
        evalJs("window.__onNativeBleState && window.__onNativeBleState(\(connected ? "true" : "false"), '\(nEsc)', '\(mEsc)');")
    }

    private func jsEscape(_ s: String) -> String {
        return s
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
    }

    private func evalJs(_ script: String) {
        DispatchQueue.main.async { [weak self] in
            self?.webView?.evaluateJavaScript(script, completionHandler: nil)
        }
    }
}

// MARK: - CoreBluetooth Delegate
extension NativeWatchBridge: CBCentralManagerDelegate, CBPeripheralDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn {
            autoAttachOrScanWatch()
        } else {
            writeChar34F1 = nil
            notifyJsBleState(connected: false, name: nil, msg: "⚠️ Hãy bật Bluetooth trên iPhone")
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String : Any], rssi RSSI: NSNumber) {
        let advName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        if isLikelyTetraWatch(peripheral.name) || isLikelyTetraWatch(advName) {
            connectToWatchPeripheral(peripheral)
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.delegate = self
        peripheral.discoverServices([svcData56FF, svcCmd55FF])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        writeChar34F1 = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.autoAttachOrScanWatch()
        }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        writeChar34F1 = nil
        notifyJsBleState(connected: false, name: peripheral.name, msg: "🔄 Đang tự nối lại ngầm với đồng hồ...")
        // Queue OS-level automatic reconnect immediately when watch returns in range!
        central.connect(peripheral, options: [CBConnectPeripheralOptionNotifyOnDisconnectionKey: true])
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let services = peripheral.services else { return }
        if !services.contains(where: { $0.uuid == svcData56FF }) {
            // Connected accessory was not the Tetra R4 watch (e.g. headphones); clear saved UUID and scan
            UserDefaults.standard.removeObject(forKey: savedUuidKey)
            central.cancelPeripheralConnection(peripheral)
            central.scanForPeripherals(withServices: nil, options: nil)
            return
        }
        for svc in services {
            if svc.uuid == svcData56FF {
                peripheral.discoverCharacteristics([charWrite34F1, charRead34F2], for: svc)
            } else if svc.uuid == svcCmd55FF {
                peripheral.discoverCharacteristics([charRead35F2], for: svc)
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard let chars = service.characteristics else { return }
        for ch in chars {
            if ch.uuid == charWrite34F1 {
                writeChar34F1 = ch
                // Send official GloryFit handshake 01 A4 AA AA
                let handshake = Data([0x01, 0xA4, 0xAA, 0xAA])
                let wType: CBCharacteristicWriteType = ch.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
                peripheral.writeValue(handshake, for: ch, type: wType)
                notifyJsBleState(connected: true, name: peripheral.name ?? "Aolon Tetra R4-822", msg: nil)
            } else if ch.uuid == charRead34F2 || ch.uuid == charRead35F2 {
                if ch.properties.contains(.notify) {
                    peripheral.setNotifyValue(true, for: ch)
                }
            }
        }
    }
}

// MARK: - CoreLocation Background GPS Delegate
extension NativeWatchBridge: CLLocationManagerDelegate {
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        if manager.authorizationStatus == .authorizedAlways || manager.authorizationStatus == .authorizedWhenInUse {
            manager.startUpdatingLocation()
            manager.startUpdatingHeading()
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard isWebReady, let loc = locations.last else { return }
        let lat = loc.coordinate.latitude
        let lng = loc.coordinate.longitude
        let acc = max(5.0, loc.horizontalAccuracy)
        let spd = loc.speed >= 0 ? loc.speed : 0.0
        let hdg = loc.course >= 0 ? loc.course : -1.0
        evalJs("window.__onNativeGpsPosition && window.__onNativeGpsPosition(\(lat), \(lng), \(acc), \(spd), \(hdg));")
    }
}

// MARK: - WKWebView Wrapper & JS Message Handler
struct WatchMapWebView: UIViewRepresentable {
    @ObservedObject var bridge: NativeWatchBridge

    func makeCoordinator() -> Coordinator {
        Coordinator(bridge: bridge)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.userContentController.add(context.coordinator, name: "tetraNative")

        let wv = WKWebView(frame: .zero, configuration: config)
        wv.scrollView.contentInsetAdjustmentBehavior = .never
        wv.scrollView.bounces = false
        wv.isOpaque = false
        wv.backgroundColor = UIColor(red: 0.03, green: 0.05, blue: 0.11, alpha: 1.0)
        bridge.webView = wv

        if let indexUrl = Bundle.main.url(forResource: "index", withExtension: "html"),
           let htmlStr = try? String(contentsOf: indexUrl, encoding: .utf8) {
            wv.loadHTMLString(htmlStr, baseURL: URL(string: "https://tetrar4.app/")!)
        }
        return wv
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKScriptMessageHandler {
        let bridge: NativeWatchBridge
        init(bridge: NativeWatchBridge) {
            self.bridge = bridge
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == "tetraNative",
                  let dict = message.body as? [String: Any],
                  let action = dict["action"] as? String else { return }

            switch action {
            case "webReady":
                bridge.onWebReady()
            case "bleWrite":
                if let nums = dict["bytes"] as? [NSNumber] {
                    let u8 = nums.map { UInt8(truncating: $0) }
                    bridge.writeBleBytes(u8)
                }
            case "bleReconnect":
                bridge.autoAttachOrScanWatch()
            case "setBackgroundNav":
                let active = (dict["active"] as? Bool) ?? false
                bridge.setBackgroundNavigation(active: active)
            case "resolveUrl":
                let reqId = (dict["reqId"] as? Int) ?? 0
                let urlStr = (dict["url"] as? String) ?? ""
                bridge.resolveShortUrl(reqId: reqId, urlString: urlStr)
            case "openExternalUrl":
                if let urlStr = dict["url"] as? String, let u = URL(string: urlStr) {
                    UIApplication.shared.open(u, options: [:], completionHandler: nil)
                }
            default:
                break
            }
        }
    }
}
