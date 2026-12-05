#!/usr/bin/env python3
"""Sends one JSON request per argument to the runner and prints each reply with its round trip.

    ./client.py '{"cmd":"ping"}' '{"cmd":"snapshot","app":"com.apple.Preferences"}'
"""
import json
import socket
import sys
import time

port = int(__import__("os").environ.get("HOBO_RUNNER_PORT", "22087"))
with socket.create_connection(("127.0.0.1", port)) as s:
    f = s.makefile("rwb")
    for arg in sys.argv[1:]:
        started = time.time()
        f.write(arg.encode() + b"\n")
        f.flush()
        line = f.readline()
        ms = (time.time() - started) * 1000
        reply = json.loads(line) if line else {"ok": False, "error": "connection closed"}
        text = json.dumps(reply)
        print(f"{ms:7.1f} ms  {arg}  ->  {text[:600]}{'…' if len(text) > 600 else ''}")
