// SPDX-License-Identifier: Apache-2.0
// Dynamic IoT Edge Telemetry & Rule Agent (ES5.1+ compatible: Node V8, QuickJS, JerryScript)
// Bit-exact parity with iot_agent.py (MicroPython & CPython 3).

var CRC32_NIB = [
    0x00000000, 0x1DB71064, 0x3B6E20C8, 0x26D930AC,
    0x76DC4190, 0x6B6B51F4, 0x4DB26158, 0x5005713C,
    0xEDB88320, 0xF00F9344, 0xD6D6A3E8, 0xCB61B38C,
    0x9B64C2B0, 0x86D3D2D4, 0xA00AE278, 0xBDBDF21C
];

var devices = {};
var crc_state = 0xFFFFFFFF;
var event_total = 0;

function crc32_update_str(crc, s) {
    var tbl = CRC32_NIB;
    var c = crc >>> 0;
    var n = s.length;
    for (var i = 0; i < n; i++) {
        var b = s.charCodeAt(i);
        c = ((c >>> 4) ^ tbl[(c ^ b) & 15]) >>> 0;
        c = ((c >>> 4) ^ tbl[(c ^ (b >>> 4)) & 15]) >>> 0;
    }
    return c >>> 0;
}

function rule_v1(pkt, dev, snap) {
    return { tag: "OK", score: 0, avg_t: pkt.t, avg_v: pkt.v, msg: "INIT" };
}

var active_rule = rule_v1;

function install_cloud_rule(rule_src) {
    active_rule = eval("(" + rule_src + ")");
    return 1;
}

function parse_kv_packet(pkt_str) {
    var pkt = {};
    var parts = pkt_str.split(";");
    for (var i = 0; i < parts.length; i++) {
        var kv = parts[i].split("=");
        if (kv.length === 2) {
            var k = kv[0];
            var v = kv[1];
            if (k === "id") {
                pkt[k] = v;
            } else {
                pkt[k] = parseInt(v, 10);
            }
        }
    }
    return pkt;
}

function process_event(pkt_str) {
    var pkt = parse_kv_packet(pkt_str);
    var dev_id = pkt.id;
    var dev = devices[dev_id];
    if (!dev) {
        dev = {
            id: dev_id,
            state: "OK",
            hist: [],
            alerts: [],
            count: 0,
            ema_t: pkt.t,
            last_alert: null
        };
        devices[dev_id] = dev;
    }
    dev.count = dev.count + 1;
    event_total = event_total + 1;

    var snap = {
        seq: pkt.seq,
        t: pkt.t,
        v: pkt.v,
        rpm: pkt.rpm,
        err: pkt.err,
        raw: pkt_str,
        alert: null
    };
    var hist = dev.hist;
    hist.push(snap);
    if (hist.length > 4) {
        hist.shift();
    }

    var res = active_rule(pkt, dev, snap);
    var resp = "ACK|" + dev_id
        + "|s=" + pkt.seq
        + "|st=" + res.tag
        + "|sc=" + res.score
        + "|at=" + res.avg_t
        + "|av=" + res.avg_v
        + "|em=" + dev.ema_t
        + "|n=" + dev.count;
    crc_state = crc32_update_str(crc_state, resp);
    return ((crc_state ^ 0xFFFFFFFF) >>> 0);
}

function get_digest() {
    return ((crc_state ^ 0xFFFFFFFF) >>> 0);
}

function get_event_total() {
    return event_total;
}
