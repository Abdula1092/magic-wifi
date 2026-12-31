import Foundation
import CoreBluetooth

/// Мост CoreBluetooth → JS. UUID как в прошивке: Nordic UART (RX — запись, TX — уведомления).
final class MagicBLE: NSObject {

    static let serviceUUID = CBUUID(string: "6E400001-B5A3-F393-E0A9-E50E24DCCA9E")
    static let rxUUID      = CBUUID(string: "6E400002-B5A3-F393-E0A9-E50E24DCCA9E")
    static let txUUID      = CBUUID(string: "6E400003-B5A3-F393-E0A9-E50E24DCCA9E")

    var onState: ((String, String) -> Void)?
    var onReply: ((String) -> Void)?

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var rx: CBCharacteristic?
    private var tx: CBCharacteristic?

    private var wantScan = false
    private var scanTimeout: DispatchWorkItem?
    private var state: String = "idle"
    private var detail: String = ""

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    /// Запуск поиска платы. Если уже подключены — ничего не делает, соединение не рвёт.
    func start() {
        guard central.state == .poweredOn else {
            wantScan = true
            setState("waiting", "Bluetooth не включён")
            return
        }
        if let p = peripheral, p.state == .connected || p.state == .connecting {
            return
        }
        beginScan()
    }

    func status() -> [String: Any] {
        return [
            "state": state,
            "detail": detail,
            "connected": (peripheral?.state == .connected),
            "canWrite": (rx != nil)
        ]
    }

    /// Отправляет команду строкой (с '\n') кусками по 18 байт.
    func send(_ command: String) -> (Bool, String) {
        guard let p = peripheral else { return (false, "плата не подключена") }
        guard p.state == .connected else { return (false, "плата не в состоянии connected") }
        guard let ch = rx else { return (false, "характеристика RX не найдена") }

        let bytes = Array((command + "\n").utf8)
        var i = 0
        while i < bytes.count {
            let end = min(i + 18, bytes.count)
            let chunk = Data(bytes[i..<end])
            p.writeValue(chunk, for: ch, type: .withResponse)
            i = end
        }
        return (true, "отправлено \(bytes.count) байт: \(command)")
    }

    private func setState(_ s: String, _ d: String) {
        state = s
        detail = d
        print("[MagicBLE] \(s): \(d)")
        onState?(s, d)
    }

    private func beginScan() {
        guard central.state == .poweredOn else { return }
        if central.isScanning { central.stopScan() }

        peripheral = nil
        rx = nil
        tx = nil

        setState("scanning", "Ищу MagicWiFi-ESP32")

        central.scanForPeripherals(
            withServices: [MagicBLE.serviceUUID],
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )

        scanTimeout?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            if self.central.isScanning {
                self.central.stopScan()
                self.setState("failed", "Плата не найдена за 15 с. Проверь питание и что в Serial есть [BLE] advertising")
            }
        }
        scanTimeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: work)
    }
}

// MARK: - CBCentralManagerDelegate

extension MagicBLE: CBCentralManagerDelegate {

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            setState("ready", "Bluetooth включён")
            if wantScan { wantScan = false; beginScan() }
        case .poweredOff:
            setState("failed", "Bluetooth выключен")
        case .unauthorized:
            setState("failed", "Bluetooth запрещён в Настройках")
        case .unsupported:
            setState("failed", "Bluetooth не поддерживается")
        case .resetting:
            setState("waiting", "Bluetooth перезапускается")
        default:
            setState("waiting", "Bluetooth недоступен")
        }
    }

    func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String : Any],
                        rssi RSSI: NSNumber) {
        central.stopScan()
        scanTimeout?.cancel()

        self.peripheral = peripheral
        peripheral.delegate = self

        let name = peripheral.name ?? (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? "?"
        setState("connecting", "Подключаюсь к \(name)")
        central.connect(peripheral, options: nil)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        setState("connected", "Подключено, ищу сервис")
        peripheral.discoverServices([MagicBLE.serviceUUID])
    }

    func centralManager(_ central: CBCentralManager,
                        didFailToConnect peripheral: CBPeripheral,
                        error: Error?) {
        rx = nil; tx = nil
        setState("failed", "Не подключилось: \(error?.localizedDescription ?? "?")")
        wantScan = true
        beginScan()
    }

    func centralManager(_ central: CBCentralManager,
                        didDisconnectPeripheral peripheral: CBPeripheral,
                        error: Error?) {
        rx = nil; tx = nil
        setState("disconnected", error?.localizedDescription ?? "Отключено")
        central.connect(peripheral, options: nil)
    }
}

// MARK: - CBPeripheralDelegate

extension MagicBLE: CBPeripheralDelegate {

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error = error {
            setState("failed", "Ошибка поиска сервисов: \(error.localizedDescription)")
            return
        }
        guard let services = peripheral.services else {
            setState("failed", "Сервисы не найдены")
            return
        }
        var found = false
        for s in services where s.uuid == MagicBLE.serviceUUID {
            found = true
            peripheral.discoverCharacteristics([MagicBLE.rxUUID, MagicBLE.txUUID], for: s)
        }
        if !found { setState("failed", "Сервис Nordic UART не найден") }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverCharacteristicsFor service: CBService,
                    error: Error?) {
        if let error = error {
            setState("failed", "Ошибка поиска характеристик: \(error.localizedDescription)")
            return
        }
        guard let chars = service.characteristics else { return }
        for c in chars {
            if c.uuid == MagicBLE.rxUUID { rx = c }
            if c.uuid == MagicBLE.txUUID { tx = c }
        }
        if let t = tx { peripheral.setNotifyValue(true, for: t) }
        if rx == nil {
            setState("failed", "RX 6E400002 не найдена (не по чему писать)")
            return
        }
        setState("ready", tx != nil ? "Готов: можно писать в RX" : "RX найден, TX отсутствует")
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didWriteValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        if let error = error {
            print("[MagicBLE] write FAILED: \(error.localizedDescription)")
        } else {
            print("[MagicBLE] write ok, \(characteristic.uuid.uuidString)")
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        if let error = error {
            print("[MagicBLE] notify error: \(error.localizedDescription)")
            return
        }
        guard let data = characteristic.value, !data.isEmpty else { return }
        let text = String(data: data, encoding: .utf8) ?? "<non-utf8 \(data.count) b>"
        print("[MagicBLE] reply: \(text)")
        onReply?(text)
    }
}