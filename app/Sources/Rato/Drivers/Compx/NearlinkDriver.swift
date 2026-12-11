import Foundation
import IOKit.hid

/// ATK or VXE NearLink mouse behind the "NK mouse NANO dongle" (0x373B:0x1216), such as the ATK A9 PLUS 2.0 NK and the
/// VXE R1 NK. This receiver has no Compx 0xFF02 collection. It talks over the 0xFF05 usage 1 collection, inside the
/// keyboard interface, with a 64-byte report 8. For now Rato only reads its battery.
final class NearlinkDriver: MouseDriver {
    let bridge: HIDDeviceBridge
    let client: NearlinkClient

    init(bridge: HIDDeviceBridge, client: NearlinkClient) {
        self.bridge = bridge
        self.client = client
    }

    var name: String { "Mouse ATK NearLink" }
    var connection: String { bridge.productName }
    var key: String { "nearlink@\(bridge.locationId)" }
    var details: [String] { ["hw        : \(bridge.description)", "driver    : NearLink, só bateria"] }

    func readBattery() throws -> BatteryState? {
        let level = try client.batteryLevel()
        let charging = (try? client.isCharging()) ?? false
        return BatteryState(percent: level, status: charging ? "carregando" : "descarregando", charging: charging,
                            voltageMv: nil, approx: false, source: "nearlink")
    }

    func readSettings() throws -> MouseSettings? { nil }

    func apply(_ change: SettingChange) throws {
        throw CompxError.notSupported("o Rato ainda não muda os ajustes de mouses NearLink")
    }

    /// The vendor 0xFF05 usage 1 collection that starts with report 8.
    static let signature: [UInt8] = [0x06, 0x05, 0xff, 0x09, 0x01, 0xa1, 0x01, 0x85, 0x08]

    static func isNearlinkReceiver(_ bridge: HIDDeviceBridge) -> Bool {
        bridge.maxOut >= NearlinkClient.reportSize && bridge.reportDescriptor.firstRange(of: signature) != nil
    }

    /// The interface also carries the keyboard reports. The filter lets only report 8 into the queue.
    static func probe(_ bridge: HIDDeviceBridge) -> [MouseDriver] {
        bridge.inputReportIDs = [NearlinkClient.reportID]
        do { try bridge.open() } catch {
            hlog("open falhou: \(bridge) — \(error)")
            return []
        }
        let d = NearlinkDriver(bridge: bridge, client: NearlinkClient(bridge: bridge))
        do {
            hlog("+ \(d.name) [\(bridge.productName)]: bateria \(try d.client.batteryLevel())%")
        } catch {
            hlog("· \(bridge.productName): \(error)")
            for line in bridge.dumpTrace() { print("      | \(line)") }
            return []
        }
        return [d]
    }
}

/// Protocol of ATK's NearLink receivers. The request goes in the 64-byte report 8:
/// [8, sum, 0x72, 2, 0, target, command, 1, zeros], with the sum of bytes 2 to 63 and target 1 (the mouse).
/// Reply: [8, 0x72, status, sequence, 0, command, 1, value]. Status 0xFF is an error, and 0x73 is an event the mouse
/// sends on its own, such as a battery change, not an answer to the request. No reply means the mouse is asleep.
final class NearlinkClient: @unchecked Sendable {
    enum Command: UInt8 {
        case batteryLevel = 0x07
        case charging = 0x0F
    }

    static let reportID: UInt8 = 8
    static let reportSize = 64
    let bridge: HIDDeviceBridge

    init(bridge: HIDDeviceBridge) { self.bridge = bridge }

    /// The request without the report id, which `setReport` puts in front.
    static func packet(_ cmd: Command) -> [UInt8] {
        var p = [UInt8](repeating: 0, count: reportSize - 1)
        p[1] = 0x72
        p[2] = 0x02
        p[4] = 0x01
        p[5] = cmd.rawValue
        p[6] = 0x01
        p[0] = p.dropFirst().reduce(0) { $0 &+ $1 }
        return p
    }

    /// The value of the reply to `cmd`, with or without the report id in byte 0. nil when the report is not that reply.
    static func value(of report: [UInt8], for cmd: Command) -> Result<UInt8, CompxError>? {
        let r = report.first == reportID ? report : [reportID] + report
        guard r.count >= 8, r[1] == 0x72, r[2] != 0x73, r[5] == cmd.rawValue else { return nil }
        return r[2] == 0xFF ? .failure(.noResponse(command: cmd.rawValue)) : .success(r[7])
    }

    func request(_ cmd: Command, timeoutMs: Int = 700, tries: Int = 2) throws -> UInt8 {
        bridge.requestLock.lock(); defer { bridge.requestLock.unlock() }
        try bridge.open()
        for _ in 0..<tries {
            _ = bridge.drainInputBodies()
            try bridge.setReport(kIOHIDReportTypeOutput, reportID: Self.reportID, body: Self.packet(cmd), mode: .embeddedAndParam)
            let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000)
            while Date() < deadline {
                for raw in bridge.drainInputBodies() {
                    if let result = Self.value(of: raw, for: cmd) { return try result.get() }
                }
                Thread.sleep(forTimeInterval: 0.005)
            }
        }
        throw CompxError.mouseOffline
    }

    /// Percentage from 1 to 100.
    func batteryLevel() throws -> Int {
        let level = Int(try request(.batteryLevel))
        guard (1...100).contains(level) else { throw CompxError.notSupported("bateria fora de 1 a 100: \(level)") }
        return level
    }

    func isCharging() throws -> Bool {
        try request(.charging) == 1
    }
}
