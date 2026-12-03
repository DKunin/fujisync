import CoreBluetooth
import Observation

@MainActor @Observable
final class BluetoothScout: NSObject, @preconcurrency CBCentralManagerDelegate {
    var message = "Advertisements can identify a nearby camera. Photo transfers use Wi-Fi."
    @ObservationIgnored private var manager: CBCentralManager?
    @ObservationIgnored private var timeout: Task<Void, Never>?
    private let services = [
        CBUUID(string: "91F1DE68-DFF6-466E-8B65-FF13B0F16FB8"),
        CBUUID(string: "117C4142-EDD4-4C77-8696-DD18EEBB770A")
    ]

    func scan() {
        if manager == nil { manager = CBCentralManager(delegate: self, queue: .main) }
        else if let manager { centralManagerDidUpdateState(manager) }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        timeout?.cancel()
        switch central.state {
        case .poweredOn:
            message = "Listening for Fujifilm Bluetooth advertisements…"
            central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
            timeout = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(12)) } catch { return }
                self?.manager?.stopScan()
                self?.message = "No Fujifilm advertisement received. Try the camera’s pairing screen."
            }
        case .unauthorized: message = "Allow Bluetooth access in System Settings."
        case .poweredOff: message = "Turn on Bluetooth in System Settings."
        case .unsupported: message = "Bluetooth Low Energy is unavailable on this Mac."
        case .resetting, .unknown: message = "Waiting for Bluetooth…"
        @unknown default: message = "Bluetooth is unavailable."
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let advertised = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name ?? "Fujifilm camera"
        guard advertised.contains(where: services.contains) || name.uppercased().hasPrefix("FUJIFILM") else { return }
        central.stopScan()
        timeout?.cancel()
        message = "\(name) discovered over Bluetooth. Open Wireless Communication or PC AutoSave on the camera to transfer photos."
    }
}
