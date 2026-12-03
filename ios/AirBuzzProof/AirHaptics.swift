// Payloads for the Air's CoAP `/settings` resource, which holds the band's haptic strength.
// Ported from AirBuzz's app/src/main/java/com/davort/airbuzz/band/AirHaptics.kt; the same resource and payloads
// are used by the MIT-licensed fitbit-air library (github.com/ThoreKoritzius/fitbit-air). See THIRD_PARTY_NOTICES.md.
// Copyright 2026 Misek AB. GPL-3.0.
import Foundation

enum AirHaptics {
    static let low = 2
    static let high = 3

    /// `PUT /settings` with this body answers with the current strength entry.
    static let readRequest: [UInt8] = [0x0A, 0x01, 0x01]

    /// One strength entry: field 1 { field 1 { field 1 = strength } }.
    static func entry(_ strength: Int) -> [UInt8] {
        precondition(strength == low || strength == high, "The Fitbit Air has two strengths: 2 or 3.")
        return [0x0A, 0x04, 0x0A, 0x02, 0x08, UInt8(strength)]
    }

    static func other(_ strength: Int) -> Int { strength == low ? high : low }

    /// `POST /settings` body for one tap at the current strength: the other strength, then the current one,
    /// so the band buzzes and keeps its setting.
    static func tapBody(current: Int) -> [UInt8] { entry(other(current)) + entry(current) }

    /// Parses the read response; nil when it is not exactly one known strength entry.
    static func parseStrength(_ body: Data) -> Int? {
        [low, high].first { Data(entry($0)) == body }
    }
}

/// Waits until Google Health's traffic on the shared channel goes quiet: start at once if nothing arrives in
/// 300 ms, otherwise once the last 1.2 s carried under 400 bytes and at least 700 ms have passed, and never wait
/// past 10 s. Ported from AirBand.kt; values from the fitbit-air library.
struct QuietWait {
    let startedAt: Double
    private var recent: [(Double, Int)] = []
    private(set) var packets = 0

    init(startedAt: Double) { self.startedAt = startedAt }

    mutating func record(_ now: Double, _ bytes: Int) {
        packets += 1
        recent.append((now, bytes))
    }

    mutating func shouldWait(_ now: Double) -> Bool {
        let elapsed = now - startedAt
        if elapsed >= 10_000 { return false }
        if packets == 0 && elapsed >= 300 { return false }
        recent.removeAll { now - $0.0 > 1_200 }
        let busy = recent.reduce(0) { $0 + $1.1 } >= 400
        return busy || elapsed < 700
    }
}
