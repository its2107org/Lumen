#!/usr/bin/env python3
"""A pretend WiZ colour bulb for the build checks. Answers on port 38899 like a real one.

Usage: fake_bulb.py LOG [BIND_ADDRESS] [MAC] [DROP]
DROP is the share of messages it ignores (0 to 1), like a real light dozing on Wi-Fi.
"""
import json
import random
import socket
import sys

bind = sys.argv[2] if len(sys.argv) > 2 else "0.0.0.0"
mac = sys.argv[3] if len(sys.argv) > 3 else "a8bb50aabbcc"
drop = float(sys.argv[4]) if len(sys.argv) > 4 else 0.0
state = {"mac": mac, "rssi": -52, "state": True, "sceneId": 0, "temp": 2700, "dimming": 80}
log = open(sys.argv[1] if len(sys.argv) > 1 else "fake_bulb.log", "a", buffering=1)

sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
if hasattr(socket, "SO_REUSEPORT"):
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEPORT, 1)
sock.bind((bind, 38899))
print(f"Pretend bulb {mac} listening on {bind}:38899, ignoring {int(drop * 100)}%", flush=True)

while True:
    data, addr = sock.recvfrom(4096)
    if drop and random.random() < drop:
        continue
    try:
        msg = json.loads(data)
    except ValueError:
        continue
    method, params = msg.get("method"), msg.get("params", {})
    log.write(f"{bind}<-{addr[0]} {method} {json.dumps(params, sort_keys=True)}\n")
    if method == "getPilot":
        reply = {"method": method, "env": "pro", "result": dict(state)}
    elif method == "setPilot":
        if "temp" in params or "r" in params or "sceneId" in params:
            for key in ("temp", "r", "g", "b", "c", "w", "sceneId", "speed"):
                state.pop(key, None)
            state["sceneId"] = 0
        state.update(params)
        reply = {"method": method, "env": "pro", "result": {"success": True}}
    elif method == "getSystemConfig":
        reply = {"method": method, "env": "pro", "result": {"mac": state["mac"], "homeId": 1, "roomId": 1,
                 "moduleName": "ESP01_SHRGB1C_31", "fwVersion": "1.31.0", "groupId": 0, "ping": 0}}
    elif method == "getModelConfig":
        reply = {"method": method, "env": "pro", "result": {"cctRange": [2200, 2700, 6500, 6500], "renderFactor": [255] * 10}}
    else:
        reply = {"method": method, "env": "pro", "error": {"code": -32601, "message": "Method not found"}}
    sock.sendto(json.dumps(reply).encode(), addr)
