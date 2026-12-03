// Makes the Fitbit Air buzz once over Bluetooth LE and Golden Gate (Fitbit's open-source CoAP-over-DTLS stack),
// sharing the band with Google Health. A port of one message buzz from AirBuzz's Android band layer
// (app/src/main/java/com/davort/airbuzz/band/AirBand.kt):
// 1. find the Air Google Health already connected and connect to it (iOS shares the one link between apps);
// 2. subscribe to the tracker channel and wait until Google Health's traffic goes quiet;
// 3. open our own DTLS session with the band's public BOOTSTRAP key, staying on the same stack when the band
//    first offers a key we don't have (-10601) and retrying 1.5 s after a lost race with Google Health (-1);
// 4. write the band's haptic strength so it pulses once and keeps its setting, and read it back;
// 5. hand the channel back with a stack that refuses every key, so the band resets its Gattlink session and
//    Google Health can handshake again, then disconnect this app.
// Steps 2, 3 and 5 follow the MIT-licensed fitbit-air library (github.com/ThoreKoritzius/fitbit-air).
// Copyright 2026 Misek AB. GPL-3.0.
import CoreBluetooth
import Foundation
import UIKit

struct BuzzError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

private struct TimedOut: Error {}

struct BuzzResult {
    let ok: Bool
    let message: String
    /// When the Air acknowledged the tap, in ms after the buzz started; the motor fires as it applies the write.
    let firstBuzzMs: Int?
    let totalMs: Int
}

private enum Step: Hashable {
    case poweredOn, found, connected, services, characteristics, subscribed, handshake, handoff
    case coap(Int)
}

private enum Handshake { case session, lostRace, silent }

@MainActor
final class AirBand: NSObject, ObservableObject {
    static let shared = AirBand()

    static let trackerService = CBUUID(string: "ABBAFF00-E56A-484C-B832-8B17CF6CBFE8")
    static let txUUID = CBUUID(string: "ABBAFF01-E56A-484C-B832-8B17CF6CBFE8")
    static let rxUUID = CBUUID(string: "ABBAFF02-E56A-484C-B832-8B17CF6CBFE8")

    private static let handshakeTimeout = 6.0
    private static let lostRaceRetry = 1.5
    private static let maxHandshakes = 3
    private static let bandSilence = 3.0
    private static let handoffTimeout = 10.0
    private static let requestTimeout = 3.0
    private static let strengthKey = "band_strength"
    private static let peripheralKey = "air_peripheral"

    @Published private(set) var busy = false

    private let log = StepLog.shared
    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var tx: CBCharacteristic?
    private var rx: CBCharacteristic?
    private var writeType: CBCharacteristicWriteType = .withoutResponse
    private var txQueue: [Data] = []

    private var session: OpaquePointer?
    private var sessionTag = 0
    private var sessionUp = false
    private var sessionRx = 0
    private var heardBand = false
    private var quiet: QuietWait?

    private var startedAt = Date()
    private var phases: [(String, Int)] = []
    private var handshakes = 0
    private var wrongKeys = 0
    private var lostRaces = 0
    private var quietPackets = 0
    private var txWritten = 0
    private var rxPackets = 0
    private var nextToken = 0

    private final class Waiter {
        let id: Int
        let resume: (Result<Any, Error>) -> Void
        init(id: Int, resume: @escaping (Result<Any, Error>) -> Void) { self.id = id; self.resume = resume }
    }
    private var waiters: [Step: Waiter] = [:]
    private var waiterID = 0

    private override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    // MARK: The buzz

    func buzz(trigger: String) async -> BuzzResult {
        guard !busy else {
            log.add("Buzz (\(trigger)) skipped: a buzz is already running")
            return BuzzResult(ok: false, message: "A buzz is already running.", firstBuzzMs: nil, totalMs: 0)
        }
        busy = true
        defer { busy = false }
        startedAt = Date()
        phases = []
        handshakes = 0; wrongKeys = 0; lostRaces = 0; quietPackets = 0; txWritten = 0; rxPackets = 0
        heardBand = false
        sessionUp = false
        let app = UIApplication.shared
        log.add("— Buzz (\(trigger)); app \(Self.describe(app.applicationState)), " +
                "phone \(app.isProtectedDataAvailable ? "unlocked" : "locked")")

        var firstBuzz: Int?
        var ok = false
        var message = ""
        do {
            try await powerOn()
            let p = try await findAir()
            try await connect(p)
            try await discover(p)
            try await waitForQuiet()
            try await handshake()
            let cached = UserDefaults.standard.integer(forKey: Self.strengthKey)
            let current: Int
            if cached == AirHaptics.low || cached == AirHaptics.high {
                current = cached
            } else {
                current = try await readStrength()
                log.add("Strength read: \(current)")
            }
            try await post(AirHaptics.tapBody(current: current))
            firstBuzz = ms()
            mark("buzzed")
            let after = try await readStrength()
            mark("strength checked")
            if after != current {
                // A wrong cached value would leave the band at the wrong strength; put it back.
                try await post(AirHaptics.entry(current))
                log.add("Strength read back as \(after); restored \(current)")
            }
            UserDefaults.standard.set(current, forKey: Self.strengthKey)
            ok = true
            message = "Buzzed once."
        } catch {
            message = "\(error)"
            log.add("Failed: \(message)")
        }
        if sessionUp { await handOff() }
        disconnect()
        let total = ms()
        log.add(stepsLine())
        log.add(ok ? "\(message) First buzz at \(firstBuzz ?? 0) ms, done at \(total) ms" : "Done at \(total) ms")
        return BuzzResult(ok: ok, message: message, firstBuzzMs: firstBuzz, totalMs: total)
    }

    private func powerOn() async throws {
        if central.state == .poweredOn { return }
        log.add("Waiting for Bluetooth (state \(central.state.rawValue))")
        let _: Bool = try await wait(.poweredOn, 5, "Bluetooth didn’t turn on.")
        mark("bluetooth on")
    }

    private func findAir() async throws -> CBPeripheral {
        let connected = central.retrieveConnectedPeripherals(withServices: [Self.trackerService])
        log.add("iOS lists \(connected.count) connected peripheral(s) with the tracker service" +
                (connected.isEmpty ? "" : ": " + connected.map { $0.name ?? "unnamed" }.joined(separator: ", ")))
        if let p = connected.first(where: { $0.name?.localizedCaseInsensitiveContains("Fitbit") == true }) ?? connected.first {
            remember(p)
            mark("found (connected)")
            return p
        }
        if let saved = UserDefaults.standard.string(forKey: Self.peripheralKey).flatMap(UUID.init(uuidString:)),
           let p = central.retrievePeripherals(withIdentifiers: [saved]).first {
            log.add("Using the Air this app found before: \(p.name ?? "unnamed")")
            mark("found (known)")
            return p
        }
        log.add("Scanning for the Fitbit Air")
        defer { central.stopScan() }
        let p: CBPeripheral = try await wait(.found, 15, "No Fitbit Air found. Is it near and paired in Google Health?") {
            central.scanForPeripherals(withServices: nil)
        }
        remember(p)
        mark("found (scan)")
        return p
    }

    private func remember(_ p: CBPeripheral) {
        UserDefaults.standard.set(p.identifier.uuidString, forKey: Self.peripheralKey)
    }

    private func connect(_ p: CBPeripheral) async throws {
        peripheral = p
        p.delegate = self
        log.add("Connecting to \(p.name ?? "the Air") (iOS: \(Self.describe(p.state)))")
        let _: Bool = try await wait(.connected, 15, "Couldn’t reach your Fitbit Air within 15 s.") {
            central.connect(p)
        }
        mark("connected")
    }

    private func discover(_ p: CBPeripheral) async throws {
        let _: Bool = try await wait(.services, 10, "Service discovery timed out.") {
            p.discoverServices([Self.trackerService])
        }
        guard let service = p.services?.first(where: { $0.uuid == Self.trackerService }) else {
            throw BuzzError("Your Fitbit Air’s tracker channel is missing.")
        }
        let _: Bool = try await wait(.characteristics, 10, "Characteristic discovery timed out.") {
            p.discoverCharacteristics([Self.txUUID, Self.rxUUID], for: service)
        }
        guard let tx = service.characteristics?.first(where: { $0.uuid == Self.txUUID }),
              let rx = service.characteristics?.first(where: { $0.uuid == Self.rxUUID }) else {
            throw BuzzError("Your Fitbit Air’s tracker channel is missing.")
        }
        self.tx = tx
        self.rx = rx
        writeType = tx.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
        log.add("Tracker channel: TX \(writeType == .withoutResponse ? "write without response" : "write"), " +
                "max write \(p.maximumWriteValueLength(for: writeType)) bytes")
        mark("discovered")
        let _: Bool = try await wait(.subscribed, 10, "Subscribing to the tracker channel timed out.") {
            p.setNotifyValue(true, for: rx)
        }
        mark("subscribed")
    }

    private func waitForQuiet() async throws {
        quiet = QuietWait(startedAt: now())
        defer { quiet = nil }
        while quiet!.shouldWait(now()) {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        quietPackets = quiet!.packets
        mark("quiet")
    }

    private func handshake() async throws {
        for attempt in 1...Self.maxHandshakes {
            handshakes = attempt
            let wrongKeysBefore = wrongKeys
            try startSession(refuseKeys: false)
            log.add("Starting the secure session (attempt \(attempt))")
            let tag = sessionTag
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.bandSilence) {
                MainActor.assumeIsolated {
                    // The band answers a new Gattlink session within about a second.
                    guard tag == self.sessionTag, !self.sessionUp, self.sessionRx == 0, !self.heardBand else { return }
                    self.finish(.handshake, .success(Handshake.silent))
                }
            }
            do {
                let outcome: Handshake = try await wait(.handshake, Self.handshakeTimeout, nil)
                switch outcome {
                case .session:
                    sessionUp = true
                    mark("session")
                    return
                case .silent:
                    destroySession()
                    throw BuzzError("Your Fitbit Air didn’t answer. Try again in a moment.")
                case .lostRace where wrongKeys > wrongKeysBefore:
                    // After the unknown key, the band's BOOTSTRAP handshake on the same stack fails with Mbed TLS
                    // INVALID_MAC (-0x7180, which Golden Gate reports as -1), and a new stack then gets BOOTSTRAP
                    // through. It isn't a race, so the new stack starts at once (3 Dec 2026: 1.5 s faster).
                    mark("handshake \(attempt) failed after the wrong key")
                    destroySession()
                case .lostRace:
                    lostRaces += 1
                    mark("handshake \(attempt) lost a race")
                    destroySession()
                    if attempt < Self.maxHandshakes {
                        log.add("Lost a handshake race with Google Health; retrying in \(Self.lostRaceRetry) s")
                        try await Task.sleep(nanoseconds: UInt64(Self.lostRaceRetry * 1e9))
                    }
                }
            } catch is TimedOut {
                mark("handshake \(attempt) timed out")
                destroySession()
            }
        }
        throw BuzzError("Google Health is using your Fitbit Air. Try again in a moment.")
    }

    private func readStrength() async throws -> Int {
        let (code, body) = try await coap(method: 3, body: AirHaptics.readRequest, maxResend: -1)
        guard code >> 5 == 2 else { throw BuzzError("Strength read rejected (\(Self.describe(code: code))).") }
        guard let strength = AirHaptics.parseStrength(body) else {
            throw BuzzError("Unexpected settings body \(body.map { String(format: "%02X", $0) }.joined(separator: " ")).")
        }
        return strength
    }

    private func post(_ body: [UInt8]) async throws {
        let (code, _) = try await coap(method: 2, body: body, maxResend: 0)
        guard code >> 5 == 2 else { throw BuzzError("Your Fitbit Air rejected the write (\(Self.describe(code: code))).") }
    }

    private func coap(method: Int32, body: [UInt8], maxResend: Int32) async throws -> (Int, Data) {
        guard let s = session else { throw BuzzError("The secure session is closed.") }
        nextToken += 1
        let token = nextToken
        do {
            return try await wait(.coap(token), Self.requestTimeout, nil) {
                let result = body.withUnsafeBufferPointer {
                    ABGG_SessionRequest(s, method, "/settings", $0.baseAddress, $0.count, maxResend, Int32(token))
                }
                if result < 0 { finish(.coap(token), .failure(BuzzError("Golden Gate couldn’t send the request (\(result))."))) }
            }
        } catch is TimedOut {
            throw BuzzError("Your Fitbit Air didn’t answer the request in \(Int(Self.requestTimeout)) s.")
        }
    }

    /// Rebuilds the stack with a resolver that refuses every key and waits for the band to resend its Gattlink session.
    private func handOff() async {
        destroySession()
        sessionUp = false
        guard peripheral?.state == .connected else { return }
        do {
            try startSession(refuseKeys: true)
            let _: Bool = try await wait(.handoff, Self.handoffTimeout, nil)
            mark("handed back")
        } catch is TimedOut {
            mark("hand-off timed out")
        } catch {
            log.add("Hand-off failed: \(error)")
        }
        destroySession()
    }

    private func disconnect() {
        destroySession()
        for step in Array(waiters.keys) { finish(step, .failure(BuzzError("cancelled"))) }
        if let p = peripheral {
            // Ends only this app's use of the link; Google Health's connection to the Air stays up.
            central.cancelPeripheralConnection(p)
        }
        peripheral = nil
        tx = nil
        rx = nil
    }

    // MARK: Golden Gate session

    private func startSession(refuseKeys: Bool) throws {
        destroySession()
        sessionTag += 1
        sessionRx = 0
        var result: Int32 = 0
        guard let s = ABGG_SessionCreate(refuseKeys, sessionTag, ggTx, ggEvent, ggResponse, &result) else {
            throw BuzzError("Golden Gate failed to start (\(result)).")
        }
        session = s
        let started = ABGG_SessionStart(s)
        if started < 0 { throw BuzzError("Golden Gate stack didn’t start (\(started)).") }
    }

    private func destroySession() {
        guard let s = session else { return }
        session = nil
        sessionTag += 1
        txQueue.removeAll()
        ABGG_SessionDestroy(s)
    }

    fileprivate func sessionSent(tag: Int, _ packet: Data) {
        guard tag == sessionTag else { return }
        txQueue.append(packet)
        pumpWrites()
    }

    private func pumpWrites() {
        guard let p = peripheral, let tx else { return }
        while !txQueue.isEmpty {
            if writeType == .withoutResponse && !p.canSendWriteWithoutResponse { return }
            p.writeValue(txQueue.removeFirst(), for: tx, type: writeType)
            txWritten += 1
        }
    }

    fileprivate func sessionEvent(tag: Int, kind: Int32, a: Int32, b: Int32) {
        guard tag == sessionTag else { return }
        if kind == ABGG_EVENT_TLS {
            switch (a, b) {
            case (2, _):
                finish(.handshake, .success(Handshake.session))
            case (3, ABGG_TLS_UNKNOWN_IDENTITY):
                // Every fresh stack is offered an unknown key first. Keep this stack up: the band then resets its
                // Gattlink session and offers BOOTSTRAP.
                wrongKeys += 1
                mark("wrong key \(wrongKeys)")
            case (3, -1):
                finish(.handshake, .success(Handshake.lostRace))
            case (3, let error):
                log.add("TLS error \(error)")
            default:
                break
            }
        } else if kind == ABGG_EVENT_STACK {
            switch UInt32(bitPattern: a) {
            case UInt32(ABGG_GATTLINK_SESSION_READY): mark("gattlink up")
            case UInt32(ABGG_GATTLINK_SESSION_RESENT): finish(.handoff, .success(true))
            default: break
            }
        }
    }

    fileprivate func sessionResponse(tag: Int, token: Int32, code: Int32, payload: Data) {
        guard tag == sessionTag else { return }
        if code < 0 {
            finish(.coap(Int(token)), .failure(BuzzError("The request failed (Golden Gate \(code)).")))
        } else {
            finish(.coap(Int(token)), .success((Int(code), payload)))
        }
    }

    private func received(_ packet: Data) {
        rxPackets += 1
        if let s = session {
            sessionRx += 1
            heardBand = true
            packet.withUnsafeBytes { ABGG_SessionReceive(s, $0.bindMemory(to: UInt8.self).baseAddress, packet.count) }
        } else {
            quiet?.record(now(), packet.count)
        }
    }

    // MARK: Waiting

    /// Suspends until [finish] is called for [step], or throws after [seconds]: a BuzzError with [timeoutMessage],
    /// or TimedOut when it is nil. [start] runs once the waiter is in place.
    private func wait<T>(_ step: Step, _ seconds: Double, _ timeoutMessage: String?, start: () -> Void = {}) async throws -> T {
        waiterID += 1
        let id = waiterID
        let value: Any = try await withCheckedThrowingContinuation { (c: CheckedContinuation<Any, Error>) in
            waiters[step] = Waiter(id: id) { c.resume(with: $0) }
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
                MainActor.assumeIsolated {
                    self.finish(step, id: id, .failure(timeoutMessage.map { BuzzError($0) as Error } ?? TimedOut()))
                }
            }
            start()
        }
        return value as! T
    }

    private func finish(_ step: Step, id: Int? = nil, _ result: Result<Any, Error>) {
        guard let waiter = waiters[step], id == nil || waiter.id == id else { return }
        waiters[step] = nil
        waiter.resume(result)
    }

    // MARK: Log helpers

    private func now() -> Double { Date().timeIntervalSince(startedAt) * 1000 }
    private func ms() -> Int { Int(now()) }

    private func mark(_ phase: String) {
        let t = ms()
        phases.append((phase, t))
        log.add("+\(t) ms \(phase)")
    }

    private func stepsLine() -> String {
        "Steps: " + (phases.isEmpty ? "none" : phases.map { "\($0.0) \($0.1) ms" }.joined(separator: ", ")) +
        "; \(handshakes) handshake\(handshakes == 1 ? "" : "s"), \(wrongKeys) wrong key\(wrongKeys == 1 ? "" : "s"), " +
        "\(lostRaces) lost race\(lostRaces == 1 ? "" : "s"); \(quietPackets) packets heard while waiting for quiet; " +
        "\(txWritten) packets written, \(rxPackets) received"
    }

    private static func describe(_ s: UIApplication.State) -> String {
        switch s { case .active: "in front"; case .inactive: "inactive"; case .background: "in background"; @unknown default: "unknown" }
    }

    private static func describe(_ s: CBPeripheralState) -> String {
        switch s { case .connected: "connected"; case .connecting: "connecting"; case .disconnected: "not connected to this app"
        case .disconnecting: "disconnecting"; @unknown default: "unknown" }
    }

    private static func describe(code: Int) -> String { "\(code >> 5).\(String(format: "%02d", code & 0x1F))" }
}

// MARK: CoreBluetooth

extension AirBand: CBCentralManagerDelegate, CBPeripheralDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        MainActor.assumeIsolated {
            switch central.state {
            case .poweredOn: finish(.poweredOn, .success(true))
            case .unauthorized: finish(.poweredOn, .failure(BuzzError("Bluetooth isn’t allowed for this app. Allow it in Settings → Apps → AirBuzz Proof.")))
            case .poweredOff: finish(.poweredOn, .failure(BuzzError("Bluetooth is off.")))
            default: break
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                                    advertisementData: [String: Any], rssi RSSI: NSNumber) {
        MainActor.assumeIsolated {
            let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name ?? ""
            let services = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
            guard name.localizedCaseInsensitiveContains("Fitbit Air") || services.contains(Self.trackerService) else { return }
            log.add("Found \(name.isEmpty ? "the Air" : name) by scanning (\(RSSI) dBm)")
            finish(.found, .success(peripheral))
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        MainActor.assumeIsolated {
            guard peripheral == self.peripheral else { return }
            finish(.connected, .success(true))
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        MainActor.assumeIsolated {
            finish(.connected, .failure(BuzzError("Couldn’t connect to your Fitbit Air: \(error?.localizedDescription ?? "unknown error").")))
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral,
                                    error: Error?) {
        MainActor.assumeIsolated {
            guard peripheral == self.peripheral else { return }
            log.add("The Air disconnected\(error.map { ": \($0.localizedDescription)" } ?? "")")
            sessionUp = false
            destroySession()
            for step in Array(waiters.keys) { finish(step, .failure(BuzzError("Your Fitbit Air disconnected."))) }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        MainActor.assumeIsolated {
            if let error { finish(.services, .failure(BuzzError("Service discovery failed: \(error.localizedDescription)"))) }
            else { finish(.services, .success(true)) }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        MainActor.assumeIsolated {
            if let error { finish(.characteristics, .failure(BuzzError("Characteristic discovery failed: \(error.localizedDescription)"))) }
            else { finish(.characteristics, .success(true)) }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic,
                                error: Error?) {
        MainActor.assumeIsolated {
            guard characteristic.uuid == Self.rxUUID else { return }
            if let error { finish(.subscribed, .failure(BuzzError("Tracker subscription failed: \(error.localizedDescription)"))) }
            else if characteristic.isNotifying { finish(.subscribed, .success(true)) }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        MainActor.assumeIsolated {
            guard characteristic.uuid == Self.rxUUID, let value = characteristic.value else { return }
            received(value)
        }
    }

    nonisolated func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        MainActor.assumeIsolated { pumpWrites() }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        MainActor.assumeIsolated {
            if let error { log.add("Tracker write failed: \(error.localizedDescription)") }
        }
    }
}

// MARK: Golden Gate callbacks (run on Golden Gate's thread)

private let ggTx: ABGGTxFn = { tag, data, size in
    guard let data else { return }
    let packet = Data(bytes: data, count: size)
    DispatchQueue.main.async { MainActor.assumeIsolated { AirBand.shared.sessionSent(tag: tag, packet) } }
}

private let ggEvent: ABGGEventFn = { tag, kind, a, b in
    DispatchQueue.main.async { MainActor.assumeIsolated { AirBand.shared.sessionEvent(tag: tag, kind: kind, a: a, b: b) } }
}

private let ggResponse: ABGGResponseFn = { tag, token, code, payload, size in
    let body = payload.map { Data(bytes: $0, count: size) } ?? Data()
    DispatchQueue.main.async {
        MainActor.assumeIsolated { AirBand.shared.sessionResponse(tag: tag, token: token, code: code, payload: body) }
    }
}
