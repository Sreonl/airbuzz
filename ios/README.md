# AirBuzz Proof for iPhone

A one-screen iPhone app that tests one thing: can an iPhone app share the Fitbit Air with Google Health, open its own secure session, and make the band pulse once? It has a **Buzz** button, a step log with timestamps and a **Copy log** button, and a "Buzz my Air" action for Shortcuts.

It is a proof, not the iPhone version of AirBuzz. It only builds for a real iPhone; the Simulator has no Bluetooth.

## How it works

`AirBuzzProof/AirBand.swift` ports one message buzz from the Android band layer (`app/src/main/java/com/davort/airbuzz/band/AirBand.kt` and `AirHaptics.kt`):

1. It finds the Air that Google Health already connected, with `retrieveConnectedPeripherals(withServices:)` for the tracker service. If that finds nothing, it tries the Air it found before, and then a scan. It never pairs, bonds or resets anything. iOS shares one Bluetooth link between apps, so connecting adds this app to Google Health's link.
2. It subscribes to the tracker channel's RX characteristic and waits until Google Health's traffic goes quiet.
3. It starts Golden Gate (Gattlink → IPv4/UDP over lwIP → DTLS server with the BOOTSTRAP key → CoAP). The band's first, unknown key (-10601) is expected. A lost race with Google Health (-1) is retried after 1.5 s, up to 3 handshakes.
4. It writes the other haptic strength and then the current one to `/settings`, so the band pulses once and keeps its strength, then reads the strength back.
5. It hands the channel back with a stack that refuses every key, waits for the band to reset its Gattlink session, and disconnects this app. Google Health's own connection stays up.

Golden Gate's C core comes from the `third_party/golden-gate` submodule (commit b8a6f25). `GoldenGate/build.sh` builds it, with Mbed TLS and lwIP, into `build/goldengate/libgoldengate.a`, and Xcode runs that script before every build. It takes about a minute the first time and is skipped after that. `AirBuzzProof/GoldenGate/ABGoldenGate.c` is the small C interface the Swift code calls.

## Build and install

Needs Xcode 27, Homebrew `cmake`, and an iPhone on iOS 27 with Developer Mode on. Signing uses Misek AB's team (`3M9F2X66YR`), set in `project.yml`. `xcodegen` regenerates `AirBuzzProof.xcodeproj` from `project.yml`.

```sh
cd ios
git submodule update --init ../third_party/golden-gate
xcodebuild -project AirBuzzProof.xcodeproj -scheme AirBuzzProof -destination 'platform=iOS,name=<iPhone name>' -allowProvisioningUpdates build
xcrun devicectl device install app --device <UDID> ~/Library/Developer/Xcode/DerivedData/AirBuzzProof-*/Build/Products/Debug-iphoneos/AirBuzzProof.app
```

Or open `AirBuzzProof.xcodeproj` in Xcode, pick the iPhone at the top, and press Run.

## Where it lives

The iPhone app stays in `ios/` of this repo and signs with Misek AB's Apple developer account, team `3M9F2X66YR` (Davor, 28 Nov 2026). It shares the `third_party/golden-gate` submodule with the Android app.

## Confirmed on hardware

- 28 Nov 2026, proof 0.1, iPhone 13 Pro on iOS 27.2.1 with Google Health paired to the Air: tapping Buzz made the Air pulse once (Davor felt it), and Google Health synced afterwards. Two buzzes reached the band at 11.1 s and 9.2 s. Both times the first handshake got the expected wrong key and then failed with -1, and the second, 1.5 s later, went straight to a session.
- 28 Nov 2026, proof 0.1, same phone: a Shortcuts automation ("When I get a notification from Messages", Run Immediately, no Notify) ran "Buzz my Air" five times, three of them with the phone locked, and the Air pulsed each time. Time from the intent starting to the band acknowledging the tap: 10.8, 9.5, 4.0, 3.5 and 3.9 s. The slow runs had the wrong key and the -1 on the first handshake; the fast ones got BOOTSTRAP straight away. The delay from the message arriving to the intent starting wasn't measured.

## The slow first handshake

When Google Health has synced recently, the band first offers Google Health's own key (an `MD-…` identity), which this app refuses. On the same stack the band then offers BOOTSTRAP, and that handshake fails with Mbed TLS `INVALID_MAC` (-0x7180) on the band's first encrypted record; Golden Gate reports it as -1 (its catch-all in `MapErrorCode`, `xp/tls/ports/mbedtls/gg_mbedtls_tls.c`). A new stack then gets BOOTSTRAP through. So it isn't a race with Google Health, and since 3 Dec 2026 the app starts the new stack at once instead of after 1.5 s. Starting a new stack as soon as the unknown key arrives doesn't work: the band offers Google Health's key again, three times out of three.

Measured on the iPhone test band, 3 Dec 2026, each buzz right after a Google Health sync: waiting 1.5 s, first buzz at 8.8 and 7.8 s; starting at once, 7.7 s (and once 0.9 s on a fast link). Without a recent sync the band offers BOOTSTRAP first and the buzz takes about 4 s. Confirmed the same evening with the change in place: four buzzes, each right after a pull-to-sync in Google Health, all took this path and all pulsed, at 7.8, 6.8, 0.9 and 0.9 s. In the two fast ones every Bluetooth round trip took about 50 ms instead of about 450 ms, so the link itself was much faster then, most likely still at the fast pace of Google Health's sync; how fast the link is matters more than the handshake. Why the MAC fails isn't known: Mbed TLS here uses the extended master secret, so the two sides may hash different handshakes. Mbed TLS debug output (`MBEDTLS_DEBUG_C`) would show it.

To read Golden Gate's handshake log, unlock the phone and launch from the Mac:

```sh
xcrun devicectl device process launch --device <UDID> --terminate-existing --console \
  --environment-variables '{"AB_AUTOBUZZ":"1","GG_LOG_CONFIG":"plist:.level=INFO;gg.xp.tls.level=FINER;gg.xp.stack-builder.level=FINE"}' \
  com.davort.airbuzz.iosproof
```

`AB_AUTOBUZZ` starts a buzz a second after launch; the step log still records it. Opening Google Health from the Mac doesn't bring the slow case back; a pull-to-sync in Google Health does.
