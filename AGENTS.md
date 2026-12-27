# AGENTS.md: working on NOOP

The rules for anyone (human or AI agent) changing this repository. Before working in an area, read its section
in [`docs/AGENT_GUIDE.md`](docs/AGENT_GUIDE.md), which has the reasons and past incidents. Also:
[`docs/CONTRIBUTING.md`](docs/CONTRIBUTING.md) (BLE safety contract, design system, recipes for a new metric,
screen, command or column), [`docs/BUILD.md`](docs/BUILD.md), [`docs/IOS.md`](docs/IOS.md),
[`docs/SCOPE.md`](docs/SCOPE.md).

## Scope limits

NOOP is an offline, on-device companion app for WHOOP 4.0 and 5.0/MG straps. Oura support is experimental, behind
`ExperimentalBrand`. A change is out of scope if it:

- adds a server, account or cloud dependency, or sends data off-device. The one exception is the default-off,
  one-way export to an endpoint the user owns (#1314, [`docs/SCOPE.md`](docs/SCOPE.md));
- adds analytics, telemetry or crash reporting that phones home;
- adds WHOOP firmware, decompiled code, logos, assets or DRM circumvention. This is clean-room work. A protocol
  fact may be re-derived with attribution, as an unvalidated candidate.

The project stays anonymous. Contributions are under [PolyForm Noncommercial 1.0.0](LICENSE).

## Where code goes

| Layer | Path |
|---|---|
| BLE frames, CRC, decoding (no CoreBluetooth) | `Packages/WhoopProtocol`, `Packages/OuraProtocol` |
| GRDB/SQLite storage and migrations | `Packages/WhoopStore` |
| HRV, recovery, strain, sleep math (no database) | `Packages/StrandAnalytics` |
| WHOOP CSV and Apple Health import | `Packages/StrandImport` |
| SwiftUI palette, components, charts | `Packages/StrandDesign` |
| Shared iOS app code | `Strand/` |
| iOS app `NOOPiOS`, shell `RootTabView`, widgets | `StrandiOS/`, `StrandiOSShared/`, `StrandiOSWidgets/` |
| iOS app tests `NOOPiOSTests` | `StrandTests/` |
| Android app (Kotlin, Compose, Room; flavors `Full`, `Demo`) | `android/` |

- Put byte-level and math-level code in `Packages/`, covered by `swift test` with no app and no strap.
- Never import AppKit, UIKit or CoreBluetooth under `Packages/`. Guard framework code with `#if canImport`.
- `project.yml` is the source of truth. Never edit or commit `Strand.xcodeproj/`. Run `xcodegen generate` after
  adding or removing files.

## Swift and Kotlin must agree

Android is a separate implementation, not shared code.

- Analytics and stored data are byte-identical. If you change a decoder, formula, migration or stored value on one
  platform, change its twin in the same PR or say why not.
- Prove it with an oracle, not by reading: compile the Swift helper alone, run it over the input range, and paste its
  output as the expected values in the Kotlin test. Add a matching test on the Swift side.
- UI matches in behavior and data, not in pixels.
- Hashes and dedup keys use a platform-neutral algorithm such as FNV-1a, never `hashValue` or `hashCode`.
- `BackupSettings.swift` and `BackupSettings.kt` carry the same `.noopbak` keys and types: Int, Double or String only.
- Room and GRDB migrations end in the same schema. Room column order matches the entity. Pin both with tests.

## Build and test

```bash
cd Packages/WhoopProtocol && swift build && swift test     # same for each package
cd android && ./gradlew testFullDebugUnitTest              # --tests "com.noop.…" to filter
cd android && ./gradlew compileFullDebugKotlin             # whole app module
Tools/ios.sh build                                         # prints the .app path
Tools/ios.sh test                                          # needs Xcode 27 and an iOS 27 simulator
IOS_DEVICE=<name or UDID> Tools/ios.sh device              # fast signed build, installed on that iPhone
Tools/test-packages.sh                                     # every Swift package; add names to limit it
```

- After a branch switch, add `--no-build-cache --rerun-tasks` to Gradle. It can serve stale generated sources.
- Android needs JDK 17. Toolchain versions and Linux setup are in the guide.

Know what covers your change before you claim it works:

- `swift-packages` CI does not compile the app. A green package suite says nothing about `Strand/` or `StrandiOS*/`.
- `app-build` CI compiles `NOOPiOS` and its tests but does not run them, and it does not run on a push to `main`.
  Run `Tools/ios.sh test` locally for app changes.
- No CI job covers Linux package builds.
- BLE, offload and live heart rate (`Strand/BLE`, `Strand/Collect`, `com.noop.ble`) need a real strap. Say what you
  tested on hardware.

## Hard rules by area

- **BLE commands.** Never add a destructive command (firmware, ship mode, power cycle, force trim, fuel-gauge reset).
  If a write cannot be shown to reverse, treat it as destructive. Open an issue before adding a new non-trivial command.
  CRC-gate every inbound frame. Put no hex frame bytes in app code.
- **`didBond`.** Several mechanisms treat "connected but never bonded" as a fault and undo your change later. Check
  every reader before you leave a strap unbonded on purpose (#1635).
- **Diagnostics.** A log line may claim only what the code observed. If you remove a wrong line, replace the evidence it
  carried. Keep rare-event evidence always on, and put per-connect readouts behind the Test Centre.
- **One fact, one source.** Do not show the same fact twice. If you must, resolve both from one function and one clock,
  and only when the thing will really happen, such as an armed alarm.
- **CI gates.** Never treat `failures == 0` as green. Require no non-success results, a stable total and the expected
  checks for the paths you touched. If a gate cannot see what breaks it, say so in its error text.
- **Strap model.** Use `DeviceFamily.forRegistryModel` on both platforms, never a string compare. Read with the
  registry's active strap id, not a BLE address.
- **`doc_comment_lint`.** It counts per file, so it points at old lines. Look at what you just inserted, usually a
  declaration placed between a neighbour and its doc comment.
- **Design system.** Use only design tokens: `StrandPalette`, `StrandFont` and shared components on iOS, `Palette` and
  `Metrics` on Android.
- **Migrations.** Add a new versioned migration with a test. Never edit an old one. Avoid window-wide deletes and
  backfill rewrites.
- **Signals from raw sensor data.** One night that matches WHOOP proves nothing. Show that the method tracks a value that
  changes. Until then, ship it as instrumentation or behind a default-off Experimental toggle, and feed it to nothing.

## Pull requests and commits

- One concern per PR. Keep protocol, migration and UI changes apart.
- Write all repository text in English, in a neutral project voice. Keep upstream credits.
- Reference issues with `Refs #N`. Do not use auto-closing keywords anywhere, including quoted text.
- Show your verification: hardware for BLE, method and test for analytics, compiled app for app-target Swift.
- Keep generated files out of git (`Strand.xcodeproj/`, `build/`, `.build/`, `*.app`). `Package.resolved` is fine.
- Bump `MARKETING_VERSION` in `project.yml` and `versionName` in `android/app/build.gradle.kts` together.
- For release credits, run `Tools/release-contributors.sh <since>` and use GitHub handles. See the guide.

If in doubt, open an issue first. Prefer the smallest correct change with a test that runs without a strap.
