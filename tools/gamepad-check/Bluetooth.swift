import CoreBluetooth
import Foundation
import IOBluetooth

struct BluetoothRow: Equatable {
    let name: String
    let id: String
    let status: String
    let likely: Bool
}

final class BluetoothScan: NSObject, CBCentralManagerDelegate {
    var onChange: () -> Void = {}
    var onConnection: (String) -> Void = { _ in }
    private var central: CBCentralManager?
    private var inquiry: IOBluetoothDeviceInquiry?
    private var paired: [BluetoothRow] = []
    private var ble: [String: BluetoothRow] = [:]
    private var bleOrder: [String] = []
    private var classic: [String: BluetoothRow] = [:]
    private var connectNote: IOBluetoothUserNotification?
    private var disconnectNotes: [String: IOBluetoothUserNotification] = [:]
    private var visible = false
    private var scanToken = 0
    private var discoveryUpdatePending = false
    private let hidService = CBUUID(string: "1812")
    private(set) var bleStatus = "BLE ready. Use scan to discover."
    private(set) var classicStatus = "Classic inquiry runs on scan."
    var rows: [BluetoothRow] {
        let pairedIDs = Set(paired.map(\.id))
        let classicRows = classic.values.filter { !pairedIDs.contains($0.id) }.sorted { $0.id < $1.id }
        let rows = paired + classicRows + bleOrder.compactMap { ble[$0] }
        return rows.filter(\.likely) + rows.filter { !$0.likely }
    }

    func start() {
        guard central == nil else { return }
        central = CBCentralManager(delegate: self, queue: .main,
                                   options: [CBCentralManagerOptionShowPowerAlertKey: false])
    }

    func scan() {
        visible = true
        ble.removeAll()
        bleOrder.removeAll()
        if inquiry == nil { classic.removeAll() }
        start()
        if let central { centralManagerDidUpdateState(central) }
        onChange()
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            if connectNote == nil {
                connectNote = IOBluetoothDevice.register(
                    forConnectNotifications: self, selector: #selector(connected(_:device:)))
            }
            refreshPaired()
            if visible { startDiscovery(central) }
            else { bleStatus = "Bluetooth on. Use scan for nearby devices." }
        case .unauthorized:
            bleStatus = "Bluetooth permission denied. Open Privacy & Security > Bluetooth."
            classicStatus = "Classic inquiry needs Bluetooth access."
        case .poweredOff:
            bleStatus = "Bluetooth is off. Turn it on in System Settings."
            paired.removeAll()
        case .unsupported:
            bleStatus = "CoreBluetooth reports this Mac does not support BLE scanning."
        case .resetting, .unknown:
            bleStatus = "Waiting for Bluetooth to initialize."
        @unknown default:
            bleStatus = "Unknown Bluetooth state."
        }
        onChange()
    }

    private func startDiscovery(_ central: CBCentralManager) {
        scanToken += 1
        let token = scanToken
        central.scanForPeripherals(withServices: nil)
        bleStatus = "Discovering BLE advertisements for 15 seconds."
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
            guard let self, self.scanToken == token, central.state == .poweredOn else { return }
            central.stopScan()
            self.visible = false
            self.bleStatus = "BLE scan finished. Results are last seen. Type scan to refresh."
            self.onChange()
        }

        guard inquiry == nil else { return }
        let search = IOBluetoothDeviceInquiry(delegate: self)
        search?.inquiryLength = 8
        search?.updateNewDeviceNames = false
        guard let search else {
            classicStatus = "Classic inquiry unavailable. Use System Settings > Bluetooth."
            return
        }
        let result = search.start()
        if result == kIOReturnSuccess {
            inquiry = search
            classicStatus = "Looking for discoverable Classic devices."
            DispatchQueue.main.asyncAfter(deadline: .now() + 18) { [weak self, weak search] in
                guard let self, let search, search === self.inquiry else { return }
                self.inquiry = nil
                _ = search.stop()
                self.classicStatus = "Classic inquiry timed out. Use System Settings > Bluetooth."
                self.onChange()
            }
        } else {
            classicStatus = "Classic inquiry unavailable (\(hexResult(result))). Use System Settings > Bluetooth."
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String
            ?? peripheral.name ?? "Unnamed BLE device"
        let services = [CBAdvertisementDataServiceUUIDsKey, CBAdvertisementDataOverflowServiceUUIDsKey]
            .flatMap { advertisementData[$0] as? [CBUUID] ?? [] }
        let id = peripheral.identifier.uuidString
        let hint = services.contains(hidService)
        if ble[id] == nil { bleOrder.append(id) }
        ble[id] = BluetoothRow(name: name, id: id,
                               status: "BLE seen \(RSSI) dBm" + (hint ? ", HID service advertised" : ""),
                               likely: controllerName(name))
        if !discoveryUpdatePending {
            discoveryUpdatePending = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) { [weak self] in
                guard let self else { return }
                self.discoveryUpdatePending = false
                self.onChange()
            }
        }
    }

    @objc(deviceInquiryDeviceFound:device:)
    func deviceInquiryDeviceFound(_ sender: IOBluetoothDeviceInquiry, device: IOBluetoothDevice) {
        DispatchQueue.main.async { [weak self] in
            guard let self, sender === self.inquiry else { return }
            let row = self.row(device, state: device.isConnected() ? "connected" : "seen")
            self.classic[row.id] = row
            self.onChange()
        }
    }

    @objc(deviceInquiryComplete:error:aborted:)
    func deviceInquiryComplete(_ sender: IOBluetoothDeviceInquiry, error: IOReturn, aborted: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self, sender === self.inquiry else { return }
            self.inquiry = nil
            for device in sender.foundDevices() as? [IOBluetoothDevice] ?? [] {
                let row = self.row(device, state: device.isConnected() ? "connected" : "seen")
                self.classic[row.id] = row
            }
            self.classicStatus = error == kIOReturnSuccess
                ? "Classic inquiry finished. Only discoverable devices respond."
                : "Classic inquiry returned \(hexResult(error)). Use System Settings > Bluetooth."
            self.onChange()
        }
    }

    private func row(_ device: IOBluetoothDevice, state: String) -> BluetoothRow {
        let name = device.name ?? "Unnamed Classic device"
        // Bluetooth Assigned Numbers: Peripheral major class, joystick/gamepad minor class.
        let deviceClass = device.classOfDevice
        let minor = (deviceClass >> 2) & 0x0f
        let gameClass = (deviceClass >> 8) & 0x1f == 5 && (minor == 1 || minor == 2)
        return BluetoothRow(name: name, id: device.addressString ?? "Unknown address",
                            status: "Classic " + state, likely: gameClass || controllerName(name))
    }

    private func refreshPaired() {
        let devices = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] ?? []
        paired = devices.map { device in
            if device.isConnected() { trackDisconnect(device) }
            return row(device, state: device.isConnected() ? "connected" : "paired, disconnected")
        }
    }

    private func trackDisconnect(_ device: IOBluetoothDevice) {
        guard let address = device.addressString, disconnectNotes[address] == nil else { return }
        disconnectNotes[address] = device.register(forDisconnectNotification: self,
                                                   selector: #selector(disconnected(_:device:)))
    }

    @objc private func connected(_ note: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.trackDisconnect(device)
            let row = self.row(device, state: "connected")
            self.classic[row.id] = row
            self.refreshPaired()
            self.onConnection("Bluetooth connected: \(row.name)")
            self.onChange()
        }
    }

    @objc private func disconnected(_ note: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let row = self.row(device, state: "disconnected")
            self.disconnectNotes.removeValue(forKey: row.id)?.unregister()
            self.classic[row.id] = row
            self.refreshPaired()
            self.onConnection("Bluetooth disconnected: \(row.name)")
            self.onChange()
        }
    }
}
