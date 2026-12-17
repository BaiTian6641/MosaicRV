#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Verify bit-exact golden parity across host CPython 3 and host Node.js V8
for the Dynamic IoT Edge Telemetry & Rule Agent (Phase 1 hot-patch + Phase 2 N=64 events),
and emit C header payloads into /tmp/w15_iot_limit_build/iot_payloads.h.
"""
from __future__ import annotations

import json
import pathlib
import subprocess
import sys

SCRIPT_DIR = pathlib.Path(__file__).resolve().parent
NUM_EVENTS = 64

RULE_V2_PY = """\
def rule_v2(pkt, dev, snap):
    hist = dev["hist"]
    n = len(hist)
    st = 0
    sv = 0
    for h in hist:
        st = st + h["t"]
        sv = sv + h["v"]
    avg_t = st // n
    avg_v = sv // n
    dev["ema_t"] = (dev["ema_t"] * 3 + pkt["t"]) >> 2
    prev_st = dev["state"]
    t = pkt["t"]
    v = pkt["v"]
    rpm = pkt["rpm"]
    err = pkt["err"]
    if err >= 2 or t >= 480 or v < 2950 or (prev_st == "CRIT" and t >= 440):
        tag = "CRIT"
    elif err == 1 or t >= 390 or rpm > 3200 or v < 3120 or (prev_st == "WARN" and t >= 360):
        tag = "WARN"
    else:
        tag = "OK"
    dt = t - 250
    dv = 3500 - v
    score = dt * 3 + (dv >> 2) + (rpm >> 5) + err * 120 + (avg_t - 250)
    msg = tag + ":" + dev["id"] + "#" + str(pkt["seq"]) + "=" + str(score)
    alert_rec = {"tag": tag, "score": score, "msg": msg, "sample": snap}
    snap["alert"] = alert_rec
    dev["state"] = tag
    dev["last_alert"] = alert_rec
    alerts = dev["alerts"]
    alerts.append(msg)
    if len(alerts) > 4:
        alerts.pop(0)
    return {"tag": tag, "score": score, "avg_t": avg_t, "avg_v": avg_v, "msg": msg}
"""

RULE_V2_JS = """\
function rule_v2(pkt, dev, snap) {
    var hist = dev.hist;
    var n = hist.length;
    var st = 0;
    var sv = 0;
    for (var i = 0; i < n; i++) {
        st = st + hist[i].t;
        sv = sv + hist[i].v;
    }
    var avg_t = (st / n) | 0;
    var avg_v = (sv / n) | 0;
    dev.ema_t = (dev.ema_t * 3 + pkt.t) >> 2;
    var prev_st = dev.state;
    var t = pkt.t;
    var v = pkt.v;
    var rpm = pkt.rpm;
    var err = pkt.err;
    var tag;
    if (err >= 2 || t >= 480 || v < 2950 || (prev_st === "CRIT" && t >= 440)) {
        tag = "CRIT";
    } else if (err === 1 || t >= 390 || rpm > 3200 || v < 3120 || (prev_st === "WARN" && t >= 360)) {
        tag = "WARN";
    } else {
        tag = "OK";
    }
    var dt = t - 250;
    var dv = 3500 - v;
    var score = dt * 3 + (dv >> 2) + (rpm >> 5) + err * 120 + (avg_t - 250);
    var msg = tag + ":" + dev.id + "#" + pkt.seq + "=" + score;
    var alert_rec = { tag: tag, score: score, msg: msg, sample: snap };
    snap.alert = alert_rec;
    dev.state = tag;
    dev.last_alert = alert_rec;
    var alerts = dev.alerts;
    alerts.push(msg);
    if (alerts.length > 4) {
        alerts.shift();
    }
    return { tag: tag, score: score, avg_t: avg_t, avg_v: avg_v, msg: msg };
}
"""


def gen_packets(n: int = NUM_EVENTS) -> list[str]:
    pkts: list[str] = []
    x = 0x13572468
    for e in range(n):
        x ^= (x << 13) & 0xFFFFFFFF
        x ^= (x >> 17) & 0xFFFFFFFF
        x ^= (x << 5) & 0xFFFFFFFF
        node_idx = x & 3
        temp = 260 + ((x >> 2) % 280)
        volt = 2850 + ((x >> 11) % 600)
        rpm = 1200 + ((x >> 21) % 2400)
        err = 2 if (((x >> 8) & 15) == 0) else (1 if (((x >> 8) & 7) == 0) else 0)
        pkts.append(f"id=node{node_idx};t={temp};v={volt};rpm={rpm};err={err};seq={e}")
    return pkts


def run_host_python(agent_py: str, pkts: list[str]) -> list[int]:
    ns: dict = {}
    exec(agent_py, ns)
    assert ns["install_cloud_rule"](RULE_V2_PY) == 1
    digests: list[int] = []
    for p in pkts:
        d = ns["process_event"](p)
        digests.append(int(d) & 0xFFFFFFFF)
    assert ns["get_event_total"]() == len(pkts)
    assert ns["get_digest"]() == digests[-1]
    return digests


def run_host_node(agent_js: str, pkts: list[str]) -> list[int]:
    harness = (
        agent_js
        + "\n"
        + f"const RULE_SRC = {json.dumps(RULE_V2_JS)};\n"
        + f"const PKTS = {json.dumps(pkts)};\n"
        + "if (install_cloud_rule(RULE_SRC) !== 1) throw new Error('install failed');\n"
        + "const out = [];\n"
        + "for (let i = 0; i < PKTS.length; i++) out.push(process_event(PKTS[i]) >>> 0);\n"
        + "if (get_event_total() !== PKTS.length) throw new Error('count mismatch');\n"
        + "if (get_digest() !== out[out.length - 1]) throw new Error('digest mismatch');\n"
        + "console.log(JSON.stringify(out));\n"
    )
    proc = subprocess.run(["node", "-e", harness], capture_output=True, text=True, check=True)
    return [int(v) & 0xFFFFFFFF for v in json.loads(proc.stdout.strip())]


def fmt_c_bytes(name: str, data: bytes) -> str:
    lines = [f"static const char {name}[] = {{"]
    for i in range(0, len(data), 16):
        chunk = data[i : i + 16]
        lines.append("    " + ", ".join(f"0x{b:02X}" for b in chunk) + ",")
    lines.append("    0x00")
    lines.append("};")
    return "\n".join(lines)


def main() -> None:
    out_h = pathlib.Path(sys.argv[1]) if len(sys.argv) > 1 else pathlib.Path("/tmp/w15_iot_limit_build/iot_payloads.h")
    out_h.parent.mkdir(parents=True, exist_ok=True)

    agent_py = (SCRIPT_DIR / "iot_agent.py").read_text(encoding="utf-8")
    agent_js = (SCRIPT_DIR / "iot_agent.js").read_text(encoding="utf-8")
    pkts = gen_packets(NUM_EVENTS)

    py_digests = run_host_python(agent_py, pkts)
    js_digests = run_host_node(agent_js, pkts)
    if py_digests != js_digests:
        for i, (a, b) in enumerate(zip(py_digests, js_digests)):
            if a != b:
                raise SystemExit(f"MISMATCH at event {i}: py=0x{a:08X} js=0x{b:08X}")
        raise SystemExit("Length mismatch!")

    golden_final = py_digests[-1]
    golden_48 = py_digests[47]
    print(f"[GOLDEN PASS] CPython 3 == Node.js V8 across all {NUM_EVENTS} events!")
    print(f"  event[0]  pkt={pkts[0]} digest=0x{py_digests[0]:08X}")
    print(f"  event[47] pkt={pkts[47]} digest=0x{golden_48:08X}")
    print(f"  event[63] pkt={pkts[63]} digest=0x{golden_final:08X}")

    py_b = agent_py.encode("utf-8")
    js_b = agent_js.encode("utf-8")
    r_py_b = RULE_V2_PY.encode("utf-8")
    r_js_b = RULE_V2_JS.encode("utf-8")

    hdr = [
        "/* SPDX-License-Identifier: Apache-2.0 */",
        "/* Auto-generated bit-exact dynamic IoT agent payloads (CPython 3 == Node V8 verified) */",
        "#ifndef IOT_PAYLOADS_H_",
        "#define IOT_PAYLOADS_H_",
        "#include <stdint.h>",
        "#include <stddef.h>",
        "",
        f"#define IOT_NUM_EVENTS        {NUM_EVENTS}U",
        f"#define IOT_GOLDEN_DIGEST_48  0x{golden_48:08X}U",
        f"#define IOT_GOLDEN_DIGEST_64  0x{golden_final:08X}U",
        f"#define IOT_AGENT_PY_LEN      {len(py_b)}U",
        f"#define IOT_AGENT_JS_LEN      {len(js_b)}U",
        f"#define IOT_RULE_V2_PY_LEN    {len(r_py_b)}U",
        f"#define IOT_RULE_V2_JS_LEN    {len(r_js_b)}U",
        "",
        fmt_c_bytes("g_iot_agent_py_src", py_b),
        "",
        fmt_c_bytes("g_iot_agent_js_src", js_b),
        "",
        fmt_c_bytes("g_iot_rule_v2_py_src", r_py_b),
        "",
        fmt_c_bytes("g_iot_rule_v2_js_src", r_js_b),
        "",
        "static const char * const g_iot_packets[IOT_NUM_EVENTS] = {",
    ]
    for p in pkts:
        hdr.append(f'    "{p}",')
    hdr.append("};")
    hdr.append("")
    hdr.append("static const uint32_t g_iot_event_golden[IOT_NUM_EVENTS] = {")
    for i in range(0, NUM_EVENTS, 8):
        hdr.append("    " + ", ".join(f"0x{d:08X}U" for d in py_digests[i : i + 8]) + ",")
    hdr.append("};")
    hdr.append("")
    hdr.append("#endif /* IOT_PAYLOADS_H_ */")
    out_h.write_text("\n".join(hdr) + "\n", encoding="utf-8")
    print(f"Wrote {out_h} ({out_h.stat().st_size} bytes)")


if __name__ == "__main__":
    main()
