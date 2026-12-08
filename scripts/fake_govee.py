#!/usr/bin/env python3
"""A pretend Govee light (LAN Control on) for the simulator self-test.

Answers "scan" on port 4001 and "devStatus" on port 4003, always to the asker's port 4002,
and takes turn / brightness / colorwc on port 4003 without answering, like a real Govee light.
Usage: fake_govee.py LOG BIND
"""
import json, select, socket, sys

log_path = sys.argv[1] if len(sys.argv) > 1 else "fake_govee.log"
bind = sys.argv[2] if len(sys.argv) > 2 else "127.0.0.8"
state = {"onOff": 0, "brightness": 50, "color": {"r": 0, "g": 0, "b": 0}, "colorTemInKelvin": 2700}

scan_sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
scan_sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
scan_sock.bind((bind, 4001))
cmd_sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
cmd_sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
cmd_sock.bind((bind, 4003))
out = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
out.bind((bind, 0))

def reply(addr, cmd, data):
    out.sendto(json.dumps({"msg": {"cmd": cmd, "data": data}}).encode(), (addr[0], 4002))

with open(log_path, "a") as log:
    while True:
        ready, _, _ = select.select([scan_sock, cmd_sock], [], [])
        for sock in ready:
            data, addr = sock.recvfrom(4096)
            try:
                msg = json.loads(data)["msg"]
            except Exception:
                continue
            cmd, body = msg.get("cmd"), msg.get("data", {})
            log.write(f"{addr} {cmd} {json.dumps(body)}\n"); log.flush()
            if cmd == "scan":
                reply(addr, "scan", {"ip": bind, "device": "1F:80:C5:32:32:36:72:4E", "sku": "H1741",
                                     "bleVersionHard": "3.01.01", "bleVersionSoft": "1.03.01",
                                     "wifiVersionHard": "1.00.10", "wifiVersionSoft": "1.02.03"})
            elif cmd == "devStatus":
                reply(addr, "devStatus", state)
            elif cmd == "turn":
                state["onOff"] = 1 if body.get("value") else 0
            elif cmd == "brightness":
                state["brightness"] = int(body.get("value", 50))
            elif cmd == "colorwc":
                state["color"] = body.get("color", state["color"])
                state["colorTemInKelvin"] = int(body.get("colorTemInKelvin", 0))
