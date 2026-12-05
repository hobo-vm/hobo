# XCUITest runner in a private device set: spike

Whether `hobo ui` can drive an iOS simulator (#61) through an XCUITest runner that hobo builds
and installs itself: no Xcode project of the user's, a device in a bundle's private device set
(`simctl --set <path>`, decision 28), and fully headless, so Simulator.app never opens.

**Result: yes, by launching the runner with `simctl launch` and not with `xcodebuild`.**
`xcodebuild test-without-building` can't see a device outside Xcode's default set. Launched
directly, with an `.xctestconfiguration` hobo writes itself, the runner runs its one "test", a
JSON-over-TCP server on 127.0.0.1, and from there reads any app's accessibility tree with
frames, taps by coordinate and by element, types text, sends hardware keys with modifiers,
swipes, long-presses and rotates the device, all with no Simulator.app. The runner builds with
plain `swiftc` from Xcode's `XCTRunner.app` template: no project, no `xcodebuild`, no signing
identity. The on-screen keyboard can be read but not shown or hidden in general (below). Run on
2026-12-05 on Xcode 27.2 (27B52), iOS 27.2 runtime, iPhone 17 and iPad Pro 13-inch (M5).

## How it works

1. **Build** (once per Xcode). Either `build-swiftc.sh`: copy
   `iPhoneSimulator.platform/Developer/Library/Xcode/Agents/XCTRunner.app`, rename its
   executable and bundle ID (`<id>.xctrunner`), compile `Runner/RunnerTests.swift` with
   `swiftc -emit-library -Xlinker -bundle -framework XCTest` into
   `PlugIns/HoboRunnerUITests.xctest` with an `Info.plist` (`XCTContainsUITests`), and sign
   ad hoc (`codesign -s -`, with the template's `RunnerEntitlements.plist`, get-task-allow). 5.6 s.
   Or `run.sh`'s route: `xcodegen` makes a project from `project.yml` and
   `xcodebuild build-for-testing … CODE_SIGNING_ALLOWED=NO` builds it, 12 s clean. Both
   runners behaved the same.
2. **Frameworks.** Built either way, the runner links `@rpath/XCTest.framework`, which the
   simulator runtime doesn't have (it has only `XCTAutomationSupport` and `XCTestSupport` in
   `/Developer/Library/PrivateFrameworks`). Either launch with
   `SIMCTL_CHILD_DYLD_FRAMEWORK_PATH=<platform>/Developer/Library/Frameworks:<platform>/Developer/Library/PrivateFrameworks`
   and `SIMCTL_CHILD_DYLD_LIBRARY_PATH=<platform>/Developer/usr/lib` (what xcodebuild does), or
   copy the closure into the app with `embed.py`: XCTest, XCTestCore, XCUIAutomation,
   XCTestSupport, XCTAutomationSupport, Testing, _Testing_Foundation, ResultDataPublisher,
   libXCTestSwiftSupport, lib_TestingInterop, 22 MB. Both worked; the embedded one needs no
   environment and nothing from Xcode at run time.
3. **Install** into the device: `simctl --set <set> install <udid> HoboRunner.app`.
4. **Configure.** `mkconfig.swift` builds an `XCTestConfiguration` (private, in XCTestCore)
   through the ObjC runtime from the macOS copy of the framework and keyed-archives it:
   `testBundleURL` (the installed `.xctest`), `productModuleName`, a new `sessionIdentifier`,
   `initializeForUITesting` YES, `reportResultsToIDE` NO, `testsDrivenByIDE` NO,
   `testsMustRunOnMainThread` YES, `testTimeoutsEnabled` NO, `inProcessParallelizationEnabled` NO,
   `automationFrameworkPath` `/Developer/Library/PrivateFrameworks/XCTAutomationSupport.framework`.
   The file goes in the runner's data container (`get_app_container … data`).
5. **Launch**: `SIMCTL_CHILD_XCTestConfigurationFilePath=<file> simctl --set <set> launch <udid> <id>.xctrunner`.
   XCTest finds no IDE to report to and runs the bundle's tests by itself; testmanagerd inside
   the simulator does the automation. The one test (`testServe`) never returns.
6. **Talk** to it on `127.0.0.1:<port>` (`SIMCTL_CHILD_HOBO_RUNNER_PORT`): the simulator shares
   the host's network, so the runner's listener is the host's. One JSON line per request, one
   per reply (`client.py`).

## What didn't work

- **`xcodebuild` against a private set.** `xcodebuild test-without-building -xctestrun … -destination id=<udid>`
  fails with `xcodebuild: error: Unable to find a device matching the provided destination specifier`
  and lists only the default set's devices. It has no device-set flag. Its frameworks hold a
  `DVTSimulatorSetLocation` default and a `customDeviceSetURL:` initializer, but xcodebuild
  refuses unknown flags (`xcodebuild: error: invalid option '-DVTSimulatorSetLocation'`), the
  name as an environment variable changed nothing, and writing it with `defaults` writes the
  user's real `com.apple.dt.xcodebuild` domain (`CFFIXED_USER_HOME` didn't redirect it), which
  would change every xcodebuild on the Mac. It was written by mistake, deleted within seconds
  and never run with. Not needed: the direct launch above does the job.
- **`simctl launch --stdout/--stderr`** left no file for the runner, in the scratch folder or in
  its own data container. Its `NSLog`s are in the device's log:
  `simctl spawn <udid> log show --predicate 'eventMessage CONTAINS "hobo-runner"'`.
- **Showing or hiding the soft keyboard in general.** XCUITest has no call for it and `simctl`
  has no option (`ui` covers appearance and contrast only; Simulator.app's "Toggle Software
  Keyboard" is its own). What does work: `keyboards` says whether one is up and where; tapping a
  text field shows it; on iPad, tapping the keyboard's `Hide keyboard` key hides it; a hardware
  Return in a single-line SwiftUI field dismissed it about a second later (app behaviour).
  Hardware keys (`typeKey`) don't switch the device into hardware-keyboard mode: the soft
  keyboard came back after each. Escape didn't hide it.

## Capabilities

Seen working, each against Settings (`com.apple.Preferences`), SpringBoard or the spike's host
app (`Host/`, a text field and an echo label), on iPhone 17 unless noted:

| Capability | How | Seen |
|---|---|---|
| Accessibility tree | `XCUIApplication(bundleIdentifier:).snapshot()`, walked: element type, identifier, label, value, title, enabled, focus, selected, frame | Settings: 167 nodes, e.g. `Button id=com.apple.settings.general label=General @(16,380 370x52)`; SpringBoard's icons and dock; the soft keyboard's keys |
| Tap at a point | springboard `coordinate(withNormalizedOffset: .zero).withOffset(dx,dy).tap()`: screen points in the interface's orientation | back button at (38,84) went back; in landscape a tap at the field's rotated frame focused it |
| Tap an element | `descendants(matching: .any).matching(id or label).firstMatch.tap()` | General opened |
| Type text | `typeText` on the app (goes to the focused element) | `hello hobo` typed |
| Hardware keys with modifiers | `typeKey(_:modifierFlags:)`, available on iOS 27 | iPhone: Left, ctrl+A, ctrl+E, shift+Left ×2 then typing gave `Yhello hoXZ` from `hello hobo`, as expected. iPad: cmd+A, then alt+Left, then typing gave `<three` as expected. shift+Tab and Escape were sent without error; no visible effect to check in the host app |
| Swipe | `coordinate.press(forDuration: 0.05, thenDragTo:)` | Settings list scrolled, scroll bar `0%` → `94%` |
| Long-press | `coordinate.press(forDuration: 1.5)` | Home Screen icon opened its menu (`Edit Home Screen`, `Remove App`) |
| Rotate | `XCUIDevice.shared.orientation = .landscapeLeft` | tree frames became 874×402; `simctl io screenshot` came out 2622×1206 and landscape |
| Keyboard state | `app.keyboards.count`, `.frame` | shown/hidden and frame, iPhone and iPad |
| Launch / activate / state | `launch()`, `activate()`, `state` | `activate` brought a backgrounded app back with its text intact |
| Home button | `XCUIDevice.shared.press(.home)` | to SpringBoard |

Not tried: listing running apps (XCUITest can't; `state` per installed bundle ID, from
`simctl listapps`, costs 0.1 ms each), and hit-testing a point (hobo would do it from the
snapshot's frames, as it can for every element).

## Things hobo has to handle

- **A failed UI action ends the runner unless caught.** XCUITest records a failed action as a
  test failure that ends the test, which is the server: tapping an element that was there at the
  query and gone at the tap (`Failed to get matching snapshot: No matches found …`), or querying
  an app that isn't running, made the runner exit cleanly (no crash). Overriding
  `record(_ issue:)` to keep the issue for the reply and not call `super` keeps it alive; it
  then answers `{"ok":false,"error":"Failed to get matching snapshot …"}` and goes on. Element
  taps also failed spuriously when the tap made the element go: tapping iPad's `Hide keyboard`
  did hide it, then reported the failure. Coordinate taps never failed, so hobo would do best
  to resolve elements from its own snapshot and tap points, which is how `UIBackend` already
  works (`click(at:)`).
- **Launching the runner takes the foreground.** The app in front went to the background (state
  2) and the Home Screen showed. Start the runner when the simulator starts, or `activate` the
  previous app after, which restored it.
- **One runner per port.** Runners on two devices listened on 22087 and 22088 at once; only the iPad's was driven while both ran.
- **Crash dialogs.** A simulator app that crashes is a host process, and its "quit unexpectedly"
  report opened a dialog on the host's desktop (seen from a different spike's KeyProbe app,
  `dev.hobo.spike.keyprobe`, two `.ips` files at 16:14). Nothing in this spike crashed: no
  `.ips` from the runner or host app, every runner exit was a clean one. Before each launch the
  spike checked that every `@rpath` library resolved, since a dyld failure would be a crash.

## Timings

M-series Mac, all with Simulator.app not running (checked with `pgrep` throughout):

| What | Time |
|---|---|
| Build, `build-swiftc.sh` | 5.6 s |
| Build, xcodegen + `xcodebuild build-for-testing`, clean | 12 s (incremental 1–2 s) |
| New device's first boot (`bootstatus -b`), iPhone 17 / iPad Pro 13 | 13 s / 13 s |
| Runner launch to listening, device already up | 2.7–3.8 s (4.9 s the first time) |
| Shut-down device: boot + install + configure + runner listening + first snapshot | 12.4 s (runner 6.8 s of it, just after boot) |
| `ping` round trip | 0.2 ms |
| Snapshot of Settings (167 nodes, 16 KB JSON) | median 43 ms (42–98; ~105 ms the first) |
| Coordinate tap | median 362 ms (355–467) |
| Element tap (query + tap) | 1.5–2.7 s |
| `typeText` of 10 characters | 393 ms; one character ~245 ms |
| One `typeKey` | 360–450 ms (up to 1 s on iPad) |
| Swipe / 1.5 s long-press | 1.3 s / 1.8 s |
| Rotate | 30–440 ms |
| `launch` of Settings / `activate` / `state` | 3.7–4.7 s / 50 ms / 0.1 ms |
| `XCUIScreen.main.screenshot()` | 54 ms |

Taps and keys wait for the app to go idle (XCUITest's quiescence), which is most of their 360 ms.

## Requirements

- **Build**: Xcode (the iOS simulator SDK, its `XCTRunner.app` template and XCTest, and
  `swiftc`). The swiftc route needs neither `xcodebuild` nor `xcodegen`.
- **Signing**: ad hoc only (`codesign -s -`); no identity, team or provisioning profile.
- **Run time**: `simctl`, which is Xcode's, so Xcode is there anyway. With `embed.py` the runner
  takes nothing else from Xcode; without it, XCTest comes from Xcode's platform through `DYLD_*`.
  The runner and its frameworks belong to one Xcode: built with 27.2 and run against the 27.2
  runtime only. Whether one built runner works across Xcode or runtime versions wasn't tested,
  so hobo would build it per Xcode (5.6 s) and cache it.
- **`mkconfig`** loads the macOS XCTestCore from Xcode to archive the configuration. The archive
  is plain `NSKeyedArchiver` data, so hobo could write it without loading the framework, but
  this wasn't tried.

## Running it

```sh
./run.sh /tmp/xcuitest-spike         # build (xcodegen + xcodebuild), make a private set, boot, install, launch
./client.py '{"cmd":"launch","app":"com.apple.Preferences"}' '{"cmd":"snapshot","app":"com.apple.Preferences"}'
./client.py '{"cmd":"tap","x":38,"y":84}' '{"cmd":"rotate","to":"left"}'
xcrun simctl --set /tmp/xcuitest-spike/devset shutdown all; xcrun simctl --set /tmp/xcuitest-spike/devset delete all
```

With no Xcode project: `./build-swiftc.sh <dir>` makes `<dir>/HoboRunner.app`
(`dev.hobo.runner.xctrunner`), `./embed.py <dir>/HoboRunner.app` makes it self-contained, then
install, `mkconfig`, and launch it as `run.sh` steps 3–4 do, with that bundle ID.

Requests (`Runner/RunnerTests.swift`): `ping`, `launch`/`activate`/`state` `{app}`, `snapshot`
`{app}`, `tap` `{x,y}`, `tapElement` `{app,match}`, `type` `{app,text}`, `key`
`{app,key,mods:[ctrl,shift,cmd,alt]}` (`escape tab return delete up down left right space` or a
character), `swipe` `{x1,y1,x2,y2}`, `longpress` `{x,y,seconds}`, `rotate`
`{to: portrait|left|right|upsidedown}`, `keyboard` `{app}`, `home`, `screenshot`, `quit`.
