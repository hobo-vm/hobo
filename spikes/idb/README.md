# idb as hobo's iOS-simulator UI driver: spike

Can `hobo ui` on an iOS simulator (#61) be built on Meta's idb? The question is whether
`idb_companion` works on this host, against a simulator in a private device set (decision 28),
headless, and which of the capabilities #61 needs it gives: the accessibility tree with
frames, tap, swipe, long press, text, hardware-keyboard keys with modifiers, rotation, and
showing or hiding the soft keyboard.

**Result: yes, every capability #61 asks for worked.** I used the idb v1.8.0 release binary
(2026-11-30), unpacked into this directory with nothing installed globally. It ran against
a device in a private set (`--device-set-path`) over a Unix socket, and Simulator.app
never opened. A warm `describe-all` of Settings took about 50 ms in the companion and 0.3 s
through the Python client. A tap took about 90 ms in the companion and 0.35 s through the
client. Run on 2026-12-05 on macOS 27.2.1, Xcode 27.2 (27B52), runtime
`com.apple.CoreSimulator.SimRuntime.iOS-27-2`, device "iPhone 17", on an M5 Pro.

## Getting idb

- **Release binary** (what this spike used): `idb-companion.macos-arm64.tar.gz` from
  github.com/facebook/idb releases. It is 31 MB packed and 115 MB unpacked. It holds
  `idb_companion`, `idb-repl`, `Resources/` (Shimulator dylibs, the SimulatorFrameworkBridge
  helpers and `ReplHost.app`) and the SwiftPM resource bundles. The binary is ad-hoc signed
  (`Signature=adhoc`) and must keep its sibling `Resources/`. A `gh release download` sets
  no quarantine flag, so it ran as is.
- **Homebrew**: `brew tap facebook/fb && brew install idb-companion`. The release ships a
  rendered `idb-companion.rb`, which installs the same tarball into `libexec`, requires
  `macos: :sequoia` and `xcode: "26.0"`, and has no `head` spec ("building idb from source
  through Homebrew has never worked"). On the day of this spike the tap still pointed at
  1.7.8, five days after 1.8.0 was released. The tap's commits also say GitHub renamed the
  organization to `meta`. Untested here.
- **Python client** `fb-idb` (`fb_idb-1.8.0-py3-none-any.whl`, from the same release). It
  went into a venv here, and nothing else needs it: the companion speaks gRPC, and the
  client's `idb_pb2` lists 57 RPCs on `CompanionService` (`accessibility_info`, `hid`,
  `set_orientation`, `setting` and others).
- **License**: MIT (repo `license`, and the formula's `license "MIT"`).
- **Maintenance**: the repo is very active. It had commits every day the week of the spike,
  and releases 1.7.5–1.8.0 between 2026-10-16 and 2026-11-30, each with an
  `arm64_tahoe` bottle. It has 206 open issues. A search for "Xcode 27" finds none. Recent open
  ones touch this use: #985 (`idb ui quiet` leaves `ApplicationAccessibilityEnabled` off, so apps
  launched after it show an empty tree), #964 (iOS 26: coordinates need halving and describe-all
  returns one element), #917 (orientation changes frame coordinates), #981 (tvOS 27 AX reads
  fail). None of those showed up here.

## Results

| Capability | How | Result |
|---|---|---|
| Companion, private set | `idb_companion --udid <u> --device-set-path <set> --grpc-domain-sock <sock>` | worked: `--list 1` showed only the spike device; logs "Loaded All Private Frameworks [CoreSimulator]" |
| Accessibility tree | `idb ui describe-all --json` (flat) and `--nested` | worked: Settings gave 16 elements with type, `AXLabel`, `AXUniqueId`, `AXValue`, frame in points, traits, enabled; `--nested` gave the hierarchy. The soft keyboard's keys appear in the tree |
| Point lookup | `idb ui describe-point 200 405` | worked: returned the "General" button (`com.apple.settings.general`) |
| Tap | `idb ui tap 201 406` | worked: opened Settings > General. Also by marker (`tap <label>`, not tried) |
| Swipe | `idb ui swipe 2 400 300 400 --duration 0.3` | worked: edge swipe went back to Settings |
| Long press | `idb ui tap 193 304 --duration 1.0` | worked: Contacts showed a contact's context menu (Message, Call, …) |
| Text | `idb ui text wifi` | worked: Settings search field's value became `wifi`. Has `--layout` for keyboard layouts |
| Keys | `idb ui key <HID usage>`, `idb ui key-sequence 79 80 81 82` | worked. Codes are USB HID keyboard-page usages (Escape 41, Tab 43, Backspace 42, arrows 79–82, a=4) |
| Modifiers | `--shift`, `--control`, `--option`, `--command` | worked: the probe app saw the modifier key go down (224 Ctrl, 225 Shift, 226 Alt, 227 Cmd), then the key carrying the flags: Escape, Shift-Tab, Ctrl-A, Ctrl-Shift-Z, Alt-A and Cmd-V all arrived as `UIKey`s with the right `modifierFlags`. In a text field, Ctrl-A, Ctrl-E and Ctrl-K edited as emacs bindings do, and Backspace and the arrows edited too |
| Rotation | `idb rotation LANDSCAPE_LEFT`, `idb ui rotate PORTRAIT` | worked: Safari's application frame became 874×402, a screenshot was 2622×1206, and a tap at landscape point coordinates hit the address bar. iPhone Settings stays portrait, as it does on a phone. `idb rotation` with no argument read `UNKNOWN` before the first set |
| Soft keyboard | `idb set hardware-keyboard enable` / `disable` | worked: enable hid the on-screen keyboard (26 key buttons → 0, field dropped to the bottom), disable brought it back. `idb get hardware-keyboard` prints nothing: it does a `defaults read` of a key that doesn't exist (the log shows "Could not find key 'hardware-keyboard'") |
| Headless | `simctl --set <set> boot`, then the companion | Simulator.app never ran (`pgrep` found nothing throughout) |

Sending hardware keys did not hide the soft keyboard: it stayed up through Backspace, the
arrows and Ctrl keys in Settings search.

Escape showed no effect in Settings search, in Safari's address bar, or on a Contacts
context menu. The probe app received it as `UIKeyInputEscape`, so idb delivers it and those
screens just don't bind it.

### Timings

The Python client adds about 0.2–0.25 s per command (`idb list-targets` alone took 0.25 s).
The companion's own times are from its log.

| Operation | Wall (client) | Companion |
|---|---|---|
| First `describe-all` after companion start (Settings) | 3.55 s | 3.29 s (turning on accessibility) |
| Warm `describe-all`, Settings (16 elements) | 0.30–0.31 s | 41–56 ms |
| Tap | 0.34–0.36 s (first one 0.93 s) | 87–91 ms (first one 688 ms) |
| Swipe, 0.3 s duration | 0.76 s | 456–477 ms |
| Key | 0.21 s | |
| Rotation | 0.11 s | |
| `simctl bootstatus -b` first boot of a new device | 20.5 s | |

## A crashing simulator app puts a dialog on the host

The first build of `keyprobe/` had no scene lifecycle (an app delegate setting
`window` alone). On iOS 27 UIKit traps at launch for that: SIGTRAP in
`_UIApplicationEvaluateRuntimeIssueForNoSceneLifecycleAdoption_block_invoke`. It crashed twice
(reports `KeyProbe-2026-12-05-161451.ips` and `…161504.000.ips` in
`~/Library/Logs/DiagnosticReports`). **Each crash put macOS's "quit unexpectedly" crash
report dialog on the host's desktop**, although the simulator was headless and Simulator.app
never ran. hobo must expect this from any simulator app that crashes, its own or the user's.
The fixed probe uses a `UIWindowSceneDelegate` (`UIApplicationSceneManifest` in `Info.plist`)
and didn't crash.

## How it would ship with hobo

hobo's formula is in its own tap (`hobo-vm/tap`). A tap formula can name a dependency in
another tap by its full name (`depends_on "facebook/fb/idb-companion"`), and Homebrew taps
it on install. That is Homebrew behaviour I didn't test here. Homebrew core wouldn't accept the
dependency. The alternatives are vendoring the release tarball (MIT, 115 MB) into hobo's own
formula as a `resource`, pinned by sha256, or downloading it on first use. hobo would talk
gRPC to the companion over a Unix socket in the bundle. It would not need the Python client.

## Running it

```sh
cd spikes/idb
gh release download v1.8.0 -R facebook/idb -D dl \
  -p 'idb-companion.macos-arm64.tar.gz' -p 'fb_idb-1.8.0-py3-none-any.whl'
mkdir companion && tar -xzf dl/idb-companion.macos-arm64.tar.gz -C companion
python3 -m venv venv && venv/bin/pip install dl/fb_idb-1.8.0-py3-none-any.whl

mkdir devset
UDID=$(xcrun simctl --set "$PWD/devset" create spike "iPhone 17" com.apple.CoreSimulator.SimRuntime.iOS-27-2)
xcrun simctl --set "$PWD/devset" bootstatus "$UDID" -b
companion/idb_companion --udid "$UDID" --device-set-path "$PWD/devset" \
  --grpc-domain-sock "$PWD/companion.sock" --log-file-path "$PWD/companion.log" &
export IDB_COMPANION="$PWD/companion.sock"

venv/bin/idb launch com.apple.Preferences
venv/bin/idb ui describe-all --json
venv/bin/idb ui tap 201 406
venv/bin/idb ui key 4 --control
venv/bin/idb rotation LANDSCAPE_LEFT
venv/bin/idb set hardware-keyboard enable
```

`keyprobe/` is the key probe: a UIKit app whose label, `AXUniqueId` `keys`, shows each key
press it gets as `usage[modifiers]'characters'`. Build and install it:

```sh
mkdir -p keyprobe/build/KeyProbe.app && cp keyprobe/Info.plist keyprobe/build/KeyProbe.app/
xcrun -sdk iphonesimulator swiftc -module-name main -target arm64-apple-ios27.0-simulator \
  keyprobe/main.swift -o keyprobe/build/KeyProbe.app/KeyProbe
codesign -s - keyprobe/build/KeyProbe.app
venv/bin/idb install keyprobe/build/KeyProbe.app && venv/bin/idb launch dev.hobo.spike.keyprobe
```

Clean up with `pkill -f idb_companion`, `xcrun simctl --set "$PWD/devset" shutdown all`,
`xcrun simctl --set "$PWD/devset" delete all`, and remove `devset`, `dl`, `companion`, `venv`
and `keyprobe/build`.
