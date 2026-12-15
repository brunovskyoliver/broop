# Android Broop parity review, December 2026

This review compares the October staging build (555) and the iOS and Android trees at e941de48, plus the Android changes through build 560. The October APK already contained Broop. Its embedded Room identity matches the v41/v42 schema. The two versions share an identity because v42 marks existing R-R samples without changing columns.

## Navigation

`Tools/test_android_broop_routes.py` checks the current 39 Swift destinations against the Android router and the instrumentation test cases. The root tabs and score drill-downs are separate. Route coverage establishes reachability in source. It cannot verify interactions or the result of a hardware operation.

| Area | Mapped destinations | Differences to keep in mind |
| --- | --- | --- |
| Overview | Sleep, full-day chart, coupled view | Native charts and gesture implementations differ. |
| Activity | Workouts, live activity, strength log, breathing, intervals | Android uses a foreground service and notifications during recording. |
| Health | Health, stress, lab book, rhythm, metric explorer, trends, hydration, compare, healthspan, mind, energy, jet lag, metric detail | Android reads Health Connect where iOS uses HealthKit. Apple Watch write-back has no direct Android target. |
| Insights | Journal, insights hub, intelligence, fused record, coach, alarms | Provider availability and alarm permissions are platform dependent. |
| Account | Settings, devices, health integration, Mi Band, data sources, backup/sync, shortcuts export, limitations, automations, Siri shortcuts equivalent, power saving, Test Centre | Android uses native launcher actions, permissions and background controls. |

## Changes since October

| Area | Android implementation or remaining gap |
| --- | --- |
| Workout detection | WorkoutDetector and the Android analysis pipeline include split handling, confidence checks, automatic saves and notifications. Manual and detected workout details show measured HR coverage. |
| Sleep and day boundaries | SleepStager trims trailing wake using strap evidence. DayCycleResolver and PhysiologicalStepCycleEngine split days without a main sleep, retaining the resting HR fallback for effort. |
| Energy and charging | Android separates active and total energy, applies the awake resting HR threshold and resolves 5/MG charging from charger events. |
| Protocol | Android already supports the raw-stream safety stop and MG ECG storage. The existing unbonded probe verifies a command response before starting sync. It remains opt-in. The iOS automatic unbonded path is not enabled on Android. Build 559 remembers a completed unbonded sync for that strap and clears the misleading history warning while the probe is enabled. |
| Background work | Build 559 moves the idle analysis interval from 30 to 60 minutes. Resume, edit and offload triggers remain independent. Health and stress release their live HR requests when stopped. Stress reads and lift display clocks resume when visible. Active workout recording and rest alerts continue independently. |
| Storage | Room v44 creates compact empty streams and schedules populated tables on external power. Each table swap is transactional, checks its row count and restores triggers. The worker reclaims free pages and runs SQLite quick_check. Existing export cursors retain their row IDs. First export restores insertion order for compact export tables. |
| Hourly compression | Room v45 adds the Swift v1 rawChunk format for heart rate, R-R, gravity, skin temperature, steps, sleep state and v18 diagnostics. The charging worker packs complete UTC hours older than six hours. It reads back each blob and checks every field in the same transaction before removing the source rows. Late writes restore the affected hour before insertion. |
| Storage differences | Android keeps full-resolution history, with the existing v18 diagnostic cap. It does not apply the iOS 30-day cutoff or thin heart rate. Hours containing nonzero Android step sync flags remain in the row table. Self-hosted push restores exported streams before taking the first snapshot and keeps them unpacked while insertion-order cursors may exist. |
| Validation limits | The route test does not run all screens. A completed sync does not establish unbonded support on every firmware. Background power consumption needs a multi-hour comparison under similar use. |
