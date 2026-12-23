---
title: iOS simulators
description: Keep, clone and run iOS simulators headless or in a window, with the same commands as a VM.
sidebar:
  order: 25
---

Hobo also runs iOS simulators, the ones Xcode installs, with the commands it has for VMs: a
simulator is made from a recipe, kept in `~/Hobo`, and started as a throwaway simulator that
deletes itself. It runs headless, and `hobo view` opens a window onto it, in its device's frame,
when you want to watch it or use it. Keep one plain simulator, then give each test run a fresh
one and install your app into it.

```console
$ hobo init --os ios && hobo create iphone
Wrote Hobo.toml for an iPhone 17 simulator on iOS 27.2
Making an iPhone 17 simulator on iOS 27.2 (24B8117)
Created iphone: iOS 27.2 (24B8117), iPhone 17

$ hobo start iphone --ephemeral
Made iphone-ae2b, a new iphone simulator without its apps or settings
iphone-ae2b is running; deleted after 30m idle or 3h running

$ hobo app install iphone-ae2b Build/MyApp.app
$ hobo app launch iphone-ae2b com.example.MyApp --env API_URL=http://127.0.0.1:8080
$ hobo screenshot iphone-ae2b -o home.png
$ hobo stop iphone-ae2b
Stopped and deleted iphone-ae2b, which was ephemeral
```

<!-- more -->

A simulator isn't a VM: it runs on this Mac's own kernel, as a set of processes that Xcode's
CoreSimulator manages. So it needs Xcode with an iOS runtime, it has no CPUs, memory or disk to
set, and it takes none of the two macOS guest slots. Hobo's simulators are its own, with their
files in `~/Hobo`: they don't appear in Xcode or Simulator.app, and hobo never touches the ones
that do.

## Make one

```sh
hobo images --os ios              # the iOS runtimes Xcode has installed
hobo images --os ios 27.2         # the device types one of them runs
hobo init --os ios                # the newest runtime, and its newest plain iPhone
hobo init --os ios 27.2 --device "iPad mini (A20 Pro)"
hobo create iphone
```

The recipe names a runtime and a device type, and nothing else:

```toml
[source]
simulator = "iOS 27.2"
device    = "iPhone 17"
```

- The runtime is named by its version, so a recipe goes on working when Xcode updates the
  runtime's build. `hobo list` shows the build a simulator was made with.
- Hobo downloads no runtime. If the one a recipe names isn't installed, `create` says which are,
  and that `xcodebuild -downloadPlatform iOS` installs the newest.
- `create` boots the new simulator once and shuts it down. That first boot takes about 20 seconds;
  afterwards it starts in two or three.
- A simulator's recipe takes no `cpus`, `memory`, `disk` or `[[provision]]` steps. Set up each run
  instead, as below.

## Test in a fresh one each run

```sh
hobo start iphone --ephemeral     # a new iphone simulator, made for this run
hobo app install iphone-ae2b Build/MyApp.app
hobo exec iphone-ae2b -- defaults write com.example.MyApp onboarded -bool true
# ...test...
hobo stop iphone-ae2b             # and it is gone
```

A simulator's clone, throwaway or kept with `hobo clone`, is a new device of the same type and
runtime, with none of the source's apps or settings, so the source can even be running while you
make one. It isn't a copy because a simulator remembers where its files were and goes on writing
there: a copy would write into its source's files on every boot. A throwaway one takes about 20
seconds to start, for its first boot.

`start`, `stop`, `clone`, `rename`, `delete`, `list` and `start --ephemeral` work as they do
[for a VM](./clones.md), with the same idle timeout and maximum life on a throwaway one. Each
running simulator has a hobo process of its own, which shuts it down and deletes an ephemeral
clone when it stops, when its time runs out, or when that process is told to end. A simulator shut
down some other way, with `simctl` say, ends the run the same way.

## Apps

```sh
hobo app install iphone Build/MyApp.app
hobo app launch iphone com.example.MyApp --env API_URL=http://127.0.0.1:8080 -- --ui-testing
hobo app launch iphone com.example.MyApp --wait     # pass its output on until it exits
hobo app terminate iphone com.example.MyApp
hobo app uninstall iphone com.example.MyApp
```

- The app is a `.app` bundle built for the simulator: an Xcode build for an iOS Simulator
  destination.
- `launch` ends a copy that is already running, so the app always has this launch's environment
  and arguments. It returns once the app is running and prints its process ID and the two files
  its stdout and stderr go to; `--json` gives them as `pid`, `stdout` and `stderr`.
- `launch --wait` prints the app's output as it comes and returns when the app exits. It exits 0
  however the app ended, since a simulator doesn't report an app's exit status: have the app print
  its result. Use it for an app that exits at once: without `--wait`, `launch` may fail because the
  app has already ended, and iOS may start such an app twice.
- A simulator shares this Mac's network. A server listening on `127.0.0.1` here is at `127.0.0.1`
  for the app, and there is no address for `hobo ip` to print.

## Commands and screenshots

```sh
hobo exec iphone -- defaults read com.example.MyApp
hobo exec iphone -- log show --last 1m --predicate 'process == "MyApp"'
hobo screenshot iphone -o home.png
hobo screenshot iphone --crop 0,0,600,400
```

- A simulator has no shell. `exec` runs one program, one of the tools the iOS runtime has
  (`defaults`, `log`, `launchctl`, `notifyutil` and a few more), with its output and its exit
  status. There is no `ssh`.
- `screenshot` captures the device's screen, whole or cropped.

## Drive an app with hobo ui

`hobo ui` works on a simulator as on a VM ([GUI testing](./gui-testing.md)), on the app in front,
with nothing installed in the simulator and Simulator.app still closed:

```sh
hobo app launch iphone com.example.MyApp
hobo ui iphone snapshot
hobo ui iphone click --text "Sign In"            # a tap
hobo ui iphone type --into e4 "Zoë"               # é, ü, ñ and the like are typed as keys
hobo ui iphone click --hold 1.5 e9                # a long press
hobo ui iphone drag 900,1200 100,1200             # a swipe
hobo ui iphone scroll 600,1800 down 4
hobo ui iphone key escape                         # and ctrl+a, shift+tab, arrows, cmd+v…
hobo ui iphone rotate landscape-left              # and portrait, landscape-right, upside-down
hobo ui iphone keyboard show                      # the on-screen keyboard; hide takes it away
hobo ui iphone button home                        # the home screen; --count 2 for the app switcher
hobo ui iphone button lock                        # lock or wake it; --hold 2 for Siri
hobo screenshot iphone --ref e9 -o button.png
```

- Points are in the screenshot's pixels, whichever way the device is turned. A simulator starts
  in portrait each time.
- Text with a character no key types, such as Chinese or an emoji, is pasted whole through the
  simulator's clipboard, which is put back afterwards, and `type` says it pasted.
- Only the app in front can be driven: `--app` naming another fails, and `hobo app launch` brings
  one to the front. `rotate`, `keyboard` and `button` act on the whole device, so they take `--app`
  and pass over it.
- `hover`, `menu`, `choose`, a right-click, a double-click and modifier keys held on a tap have no
  touch-screen counterpart, and refuse with the reason.
- `button home` works on a device with Face ID too, which has no Home button: it goes home as a
  swipe up would. After `button lock`, a second `button lock` wakes the device and
  `button home` unlocks it. On a device that is still asleep, `button home` only wakes it, and a
  second one unlocks it. `button lock` returns once the screen has gone dark or lit up, which takes
  a second or two.

## Its window

```sh
hobo view iphone                  # a window onto a running simulator
hobo start iphone --gui           # boot it and open the window
```

The window shows the simulator's screen live, inside the frame of the device it is, with the
device's buttons on its sides. Click or drag on the screen to touch it, type to use it as a
hardware keyboard, and click a button on the frame to press it; the Device menu also has Home
(⇧⌘H) and Lock (⌘L). Drag the frame to move the window, and resize it from its edges.

Closing the window asks whether to keep the simulator running headless or shut it down; `hobo view`
brings the window back. While it shows, an ephemeral clone's idle timeout and maximum life wait, as
they do for a VM's window. The window is hobo's own: Simulator.app still never opens.

## What a simulator doesn't do

These refuse a simulator, with an error that says so: `ssh`, `cp`, `rm`, `ip`, `suspend`,
`snapshot`, `provision`, shared folders, and `set` for anything but `--keep`.
