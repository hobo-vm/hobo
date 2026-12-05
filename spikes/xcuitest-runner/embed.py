#!/usr/bin/env python3
"""Copies into <app>/Frameworks every @rpath library the runner and its test bundle need, from
Xcode's iPhoneSimulator platform, then signs them ad hoc. The runner then launches with no
DYLD_* environment and nothing from Xcode at run time.

    ./embed.py <HoboRunner.app>
"""
import os
import shutil
import subprocess
import sys

app = sys.argv[1]
platform = subprocess.run(["xcrun", "--sdk", "iphonesimulator", "--show-sdk-platform-path"],
                          capture_output=True, text=True, check=True).stdout.strip() + "/Developer"
search = [platform + "/Library/Frameworks", platform + "/Library/PrivateFrameworks", platform + "/usr/lib"]
executable = app + "/" + subprocess.run(["plutil", "-extract", "CFBundleExecutable", "raw", app + "/Info.plist"],
                                        capture_output=True, text=True, check=True).stdout.strip()


def rpath_deps(binary):
    lines = subprocess.run(["otool", "-L", "-arch", "arm64", binary], capture_output=True, text=True).stdout.splitlines()[1:]
    return [l.strip().split(" (")[0][len("@rpath/"):] for l in lines if l.strip().startswith("@rpath/")]


os.makedirs(app + "/Frameworks", exist_ok=True)
todo = [executable] + [os.path.join(dp, f) for dp, _, fs in os.walk(app + "/PlugIns") for f in fs
                       if f == os.path.basename(dp).rsplit(".", 1)[0]]
seen, missing = set(), []
while todo:
    for rel in rpath_deps(todo.pop()):
        if rel in seen:
            continue
        seen.add(rel)
        top = rel.split("/")[0]
        src = next((s + "/" + top for s in search if os.path.exists(s + "/" + rel)), None)
        if src is None:
            missing.append(rel)
            continue
        dst = app + "/Frameworks/" + top
        if not os.path.exists(dst):
            if os.path.isdir(src):
                shutil.copytree(src, dst, symlinks=True)
            else:
                shutil.copy2(src, dst)
        todo.append(app + "/Frameworks/" + rel)
if missing:
    sys.exit(f"missing, not launching this: {missing}")
for f in sorted(os.listdir(app + "/Frameworks")):
    subprocess.run(["codesign", "-f", "-s", "-", app + "/Frameworks/" + f], check=True, capture_output=True)
for d in os.listdir(app + "/PlugIns"):
    subprocess.run(["codesign", "-f", "-s", "-", app + "/PlugIns/" + d], check=True, capture_output=True)
subprocess.run(["codesign", "-f", "-s", "-", "--entitlements", app + "/RunnerEntitlements.plist", app], check=True, capture_output=True)
print("embedded:", ", ".join(sorted(seen)))
