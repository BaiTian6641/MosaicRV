# SPDX-License-Identifier: Apache-2.0
# Dynamic IoT Edge Telemetry & Rule Agent (Unmodified MicroPython / CPython 3)
# Bit-exact parity with iot_agent.js (Node V8, QuickJS, JerryScript).

CRC32_NIB = [
    0x00000000, 0x1DB71064, 0x3B6E20C8, 0x26D930AC,
    0x76DC4190, 0x6B6B51F4, 0x4DB26158, 0x5005713C,
    0xEDB88320, 0xF00F9344, 0xD6D6A3E8, 0xCB61B38C,
    0x9B64C2B0, 0x86D3D2D4, 0xA00AE278, 0xBDBDF21C,
]

devices = {}
crc_state = 0xFFFFFFFF
event_total = 0

def crc32_update_str(crc, s):
    tbl = CRC32_NIB
    c = crc
    for ch in s:
        b = ord(ch)
        c = ((c >> 4) ^ tbl[(c ^ b) & 15]) & 0xFFFFFFFF
        c = ((c >> 4) ^ tbl[(c ^ (b >> 4)) & 15]) & 0xFFFFFFFF
    return c

def rule_v1(pkt, dev, snap):
    return {"tag": "OK", "score": 0, "avg_t": pkt["t"], "avg_v": pkt["v"], "msg": "INIT"}

active_rule = rule_v1

def install_cloud_rule(rule_src):
    global active_rule
    ns = {}
    exec(rule_src, ns)
    active_rule = ns["rule_v2"]
    return 1

def parse_kv_packet(pkt_str):
    pkt = {}
    parts = pkt_str.split(";")
    for item in parts:
        kv = item.split("=")
        if len(kv) == 2:
            k = kv[0]
            v = kv[1]
            if k == "id":
                pkt[k] = v
            else:
                pkt[k] = int(v)
    return pkt

def process_event(pkt_str):
    global crc_state, event_total
    pkt = parse_kv_packet(pkt_str)
    dev_id = pkt["id"]
    if dev_id not in devices:
        devices[dev_id] = {
            "id": dev_id,
            "state": "OK",
            "hist": [],
            "alerts": [],
            "count": 0,
            "ema_t": pkt["t"],
            "last_alert": None,
        }
    dev = devices[dev_id]
    dev["count"] = dev["count"] + 1
    event_total = event_total + 1

    snap = {
        "seq": pkt["seq"],
        "t": pkt["t"],
        "v": pkt["v"],
        "rpm": pkt["rpm"],
        "err": pkt["err"],
        "raw": pkt_str,
        "alert": None,
    }
    hist = dev["hist"]
    hist.append(snap)
    if len(hist) > 4:
        hist.pop(0)

    res = active_rule(pkt, dev, snap)
    resp = (
        "ACK|" + dev_id
        + "|s=" + str(pkt["seq"])
        + "|st=" + res["tag"]
        + "|sc=" + str(res["score"])
        + "|at=" + str(res["avg_t"])
        + "|av=" + str(res["avg_v"])
        + "|em=" + str(dev["ema_t"])
        + "|n=" + str(dev["count"])
    )
    crc_state = crc32_update_str(crc_state, resp)
    return (crc_state ^ 0xFFFFFFFF) & 0xFFFFFFFF

def get_digest():
    return (crc_state ^ 0xFFFFFFFF) & 0xFFFFFFFF

def get_event_total():
    return event_total
