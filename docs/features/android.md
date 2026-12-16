---
title: Android emulators
description: Keep, clone and run Android emulators headless, with the same commands as a VM.
sidebar:
  order: 27
---

Hobo also runs Android emulators, with the Android SDK on your Mac and the commands it has for VMs:
an emulator is made from a recipe, kept in `~/Hobo`, and cloned for a run that deletes itself. It
runs headless, so a test or an agent can install an app, drive it and look at the screen without a
window opening on your Mac. Prepare one emulator with the apps and settings you want, then give
each run its own copy.

```console
$ hobo init --os android && hobo create droid
Wrote Hobo.toml for a Pixel 9 emulator on Android 16 (API 36), google_apis
Making a Pixel 9 emulator on Android 16 (API 36), google_apis
Created droid: Android 16 (API 36), Pixel 9, 4 CPUs, 4GB memory

$ hobo start droid --ephemeral
Cloned droid to droid-caff
droid-caff is running (adb connect 127.0.0.1:5705); deleted after 30m idle or 3h running

$ hobo app install droid-caff app-debug.apk
$ hobo app launch droid-caff com.example.myapp
$ hobo screenshot droid-caff -o home.png
$ hobo stop droid-caff
Stopped and deleted droid-caff, which was ephemeral
```

<!-- more -->

## What you need

Hobo uses the Android SDK you have, and downloads nothing itself. It looks where `ANDROID_HOME`
says, then where Android Studio keeps it (`~/Library/Android/sdk`), then where Homebrew's
command-line tools do. The SDK needs the emulator, the platform tools and a system image for Apple
silicon (`arm64-v8a`). Install them from Android Studio's SDK Manager, or with:

```sh
brew install --cask android-commandlinetools
sdkmanager --sdk_root="$HOME/Library/Android/sdk" emulator platform-tools 'system-images;android-36;google_apis;arm64-v8a'
```

When something is missing, `create` and `start` name it and print the command that installs it.

## Make one

```sh
hobo images --os android          # the system images the SDK has
hobo init --os android            # the newest of them, as a Pixel 9
hobo init --os android 36 --variant default --device "Pixel Tablet"
hobo create droid
```

```toml
cpus   = 4
memory = "4GB"
disk   = "8GB"

[source]
android = "36"
variant = "google_apis"
device  = "Pixel 9"
```

- `android` is the API level, as in the SDK's package names. `hobo images` shows the Android
  version beside each.
- `variant` is the kind of system image: `google_apis` (with Google's services), `default` (without)
  or `google_apis_playstore` (with the Play Store).
- `device` sets the size and density of the screen: Pixel 9, 9a, 9 Pro, 9 Pro XL, 9 Pro Fold or
  Pixel Tablet.
- `create` boots the new emulator once, which takes about 25 seconds, and shuts it down. Later
  starts take about 15.
- There are no `[[provision]]` steps. Start the emulator, set it up with `hobo app install` and
  `hobo exec`, and stop it: its clones have what you did. `hobo set --cpus` and `--memory` change
  its hardware later, but its disk keeps the size it was made with.

## Test in a copy each run

`hobo start droid --ephemeral` boots a copy with the apps, files and settings `droid` has, and
deletes it when it stops or its time runs out, as it does [for a VM](./clones.md). Stop `droid`
itself first, since its disk can't be copied while it runs. `clone`, `rename`, `delete`, `list`
and `set --keep` work as they do for a VM too. Each running emulator takes about 2.5 GB of memory
at the default size, and none of the two macOS guest slots.

## Apps

```sh
hobo app install droid app-debug.apk
hobo app launch droid com.example.myapp -- --es server http://10.0.2.2:8080
hobo app launch droid com.example.myapp --wait     # pass its log on until it exits
hobo app terminate droid com.example.myapp
hobo app uninstall droid com.example.myapp
```

- `install` takes an APK file, and replaces a copy already there without losing its data.
- `launch` opens the app's launcher screen in a new process, ending one already running. What
  follows `--` goes to Android's `am start`, so `--es key value` passes the app a string extra.
  There is no `--env`: an Android app has no environment to set.
- `launch --wait` prints what the app writes to Android's log and returns when the app exits.
- **A server on your Mac is at `10.0.2.2`** for the app. `127.0.0.1` there is the emulator itself.

## Commands, files and screenshots

```sh
hobo exec droid -- getprop ro.build.version.release
hobo exec droid -- sh -c 'logcat -d | grep MyApp'
hobo cp fixtures droid:/sdcard/Download/
hobo cp droid:/sdcard/Pictures/shot.jpg .
hobo rm droid:/sdcard/Download/fixtures
hobo screenshot droid -o home.png
```

- `exec` runs a command in Android's own shell, as the user `shell`, which isn't root, and gives
  its output and exit status. An app's private files are out of its reach, but for an app built
  debuggable: `hobo exec droid -- run-as com.example.myapp ls files`.
- Paths start at `/data/local/tmp`, which `shell` can write to and run programs from. `/sdcard` is
  the shared storage that apps see.

## Drive an app with hobo ui

`hobo ui` works on an emulator as on a VM ([GUI testing](./gui-testing.md)), on the app in front,
with nothing to install in it or add to the app:

```sh
hobo ui droid snapshot
hobo ui droid click --text "Sign in"             # a tap
hobo ui droid click --hold 1.5 e9                 # a long press
hobo ui droid type --into e4 "Zoë"
hobo ui droid scroll 500,1500 down 4
hobo ui droid drag 900,1200 100,1200              # a swipe
hobo ui droid rotate landscape-left               # and portrait, landscape-right, upside-down
hobo ui droid keyboard show                       # the on-screen keyboard; hide takes it away
hobo ui droid button back                         # and home, recents, lock
```

- Points are in the screenshot's pixels, whichever way the device is turned.
- Text with a character the keyboard has no key for, such as Chinese or an emoji, is pasted whole,
  and `type` says it pasted.
- `hover`, `menu`, `choose`, a right-click, a double-click and modifier keys held on a tap have no
  touch-screen counterpart, and refuse with the reason.

## Use your own adb

Hobo's emulators don't appear in `adb devices`, so a build or script that installs to whatever is
connected never finds one by surprise. To use Android Studio, Gradle or your own `adb` with one,
connect it to the address `hobo start` prints, which is also `adbAddress` in `hobo list --json`:

```sh
adb connect 127.0.0.1:5705
adb -s 127.0.0.1:5705 logcat
```

The address can differ at each start.

## What an emulator doesn't do

These refuse an emulator, with an error that says so: `view` and `start --gui` (it has no window),
`ssh`, `ip`, `suspend`, `snapshot`, `provision`, shared folders, and `set --disk`.
