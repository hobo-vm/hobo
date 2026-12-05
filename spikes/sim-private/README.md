# Driving a simulator through Apple's private simulator frameworks: spike

Whether `hobo ui` (#61) can read an iOS simulator's accessibility tree and send it touches, keys,
buttons and rotations from the host, with no agent in the simulator and no Simulator.app, the way
idb does: CoreSimulator for the device, SimulatorKit's HID client for input,
AccessibilityPlatformTranslation for the tree.

**Result: yes, every capability #61 lists works, headless, on a device in a private device set.**
Run on 2026-12-05 on Xcode 27.2 (27B52), iOS 27.2 simulator (iPhone 17), macOS 27, M5 Pro.

| Capability | How | Seen |
| --- | --- | --- |
| Tree with frames, roles, labels, values, identifiers | `AXPTranslator.sharedInstance` with a bridge-token delegate that forwards each `AXPTranslatorRequest` to `-[SimDevice sendAccessibilityRequestAsync:completionQueue:completionHandler:]`; `frontmostApplicationWithDisplayId:bridgeDelegateToken:` → `macPlatformElementFromTranslation:` → NSAccessibility (`accessibilityChildren`, `accessibilityFrame`, …) | Settings, Safari, SpringBoard and a long-press menu; frames in points, in the interface's orientation |
| Hit-test | `objectAtPoint:displayId:bridgeDelegateToken:` | the element under a point |
| AXPress | `accessibilityPerformPress` on the element | opened Safari's Customize Start Page |
| Tap, long-press | `SimDeviceLegacyHIDClient` (`initWithDevice:error:`, `sendWithMessage:freeWhenDone:completionQueue:completion:`) with `IndigoHIDMessageForMouseNSEvent`'s touch, repacked as idb does: event type 2, two 144-byte payloads, the second marked 1, 2, the point as a fraction of the portrait screen | tap opened General; held 1.5 s opened an icon's context menu |
| Swipe | a touch down, then touch-downs along the path, then up | scrolled Settings |
| Keys, modifiers, typing | `IndigoHIDMessageForKeyboardArbitrary(usage, 1 down / 2 up)`, HID usages, modifiers held around the key | typed "Wi Fi" (Shift for capitals); Cmd-A then Delete emptied the field |
| Hardware buttons | `IndigoHIDMessageForButton(0 home / 1 lock, direction, 0x33)` | Home went to SpringBoard |
| Soft keyboard | `-[SimDevice setHardwareKeyboardEnabled:keyboardType:error:]`: off shows the on-screen keyboard, on hides it | screenshots |
| Rotation | a GraphicsServices event, type 50 (device orientation changed) with the host flag 0x20000, data size 4 at 0x48 and the orientation (1–4) at 0x4c, an 0x50-byte Mach message (id 0x7b) to the device's `PurpleWorkspacePort` (`-[SimDevice lookup:error:]`) | Safari's frame became 874×402; `simctl io screenshot` came out 2622×1206 |

Timings: a full tree of Settings 0.04 s per process once the device's accessibility is up (the
first request after boot took 3.4 s); a tap 0.06 s; a key 0.01 s; AXPress 0.19 s.

What to know:

- **Touches are in portrait device coordinates; the tree and screenshots follow the rotation.**
  After rotating to 4 (landscape, 874×402 in the tree), a point (x′, y′) is touched at
  (y′, 874 − x′) of the portrait screen; the other mapping missed. hobo has to map by the
  orientation it set.
- A touch built from `IndigoHIDMessageForMouseNSEvent` alone is accepted and does nothing; it has
  to be repacked as above. A `LeftMouseDragged` type makes the function return NULL (a crash
  sending it), so moves are touch-downs.
- The first layout tried for the rotation event, a 64-bit `GSEventRecord` (108 bytes, no host
  flag), was accepted and did nothing.
- The on-screen keyboard isn't in the frontmost app's tree: it's another process's. Typing goes
  through HID keys, which needs no keyboard on screen.
- Escape, Control-letter, Shift-Tab and arrows go through the same key path as Cmd-A; only Cmd-A
  and Delete were checked to have an effect here.
- Everything comes from Xcode (`SimulatorKit` is in `Xcode.app/Contents/SharedFrameworks`) and the
  OS (`CoreSimulator`, `AccessibilityPlatformTranslation`), loaded with `dlopen` and called through
  the Objective-C runtime: no entitlement, no signing, nothing installed in the simulator. None of
  it is API: an Xcode update can rename or change any of it, and the repacked touch and the
  rotation message are byte layouts copied from idb.

## Running it

```
clang -fobjc-arc -framework Foundation -framework AppKit probe.m -o probe
S=$(mktemp -d); U=$(xcrun simctl --set "$S" create probe "iPhone 17" com.apple.CoreSimulator.SimRuntime.iOS-27-2)
xcrun simctl --set "$S" bootstatus "$U" -b
xcrun simctl --set "$S" launch "$U" com.apple.Preferences
./probe "$S" "$U" tree
./probe "$S" "$U" tap 201 406           # General
./probe "$S" "$U" swipe 200 700 200 200 0.5
./probe "$S" "$U" text "Wi Fi"
./probe "$S" "$U" key 4 227             # Cmd-A: usage 4 with Left GUI held
./probe "$S" "$U" hwkbd 0               # show the soft keyboard
./probe "$S" "$U" rotate 4              # landscape; 1 back to portrait
xcrun simctl --set "$S" shutdown all; xcrun simctl --set "$S" delete all
```

`probe.m`'s header lists every command.
