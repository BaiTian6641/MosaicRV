// SPDX-License-Identifier: Apache-2.0
// Wave 17 Stress Workload 5: `net_switch` (Simulated Network Switch Pipeline)
//   5A. Synthetic burst generator: 96 variable-length L2 Ethernet / 802.1Q VLAN /
//       QinQ + L3 IPv4 (RFC 1071 checksum) + L4 TCP/UDP + IEEE 802.3 FCS CRC32 frames
//   5B. L2/VLAN/L3/L4 header parser + IPv4 checksum & Ethernet CRC32 verifier
//   5C. LPM binary/radix Trie IPv4 routing table lookup (48 CIDR prefixes /8../32)
//   5D. eBPF-style XDP/ACL bytecode packet filter VM (branchy switch & rule dispatch)
//   5E. 4-priority QoS ring-buffer enqueue / weighted round-robin dequeue, TTL
//       decrement + incremental RFC 1624 checksum update + next-hop MAC rewrite + FCS
#include "stress_common.h"

#define NET_MAX_PKTS    80u
#define NET_PKT_STRIDE  160u
#define NET_TRIE_NODES  256u
#define NET_QOS_QUEUES  4u
#define NET_QOS_CAP     16u

static uint8_t  g_pkt_pool[NET_MAX_PKTS * NET_PKT_STRIDE];
static uint16_t g_pkt_len[NET_MAX_PKTS];

// LPM Binary/Prefix Routing Trie
typedef struct {
  int16_t  child[2];
  int16_t  next_hop;  // -1 = no route at this node
  uint8_t  out_port;
  uint8_t  flags;
} LpmNode;

static LpmNode g_trie[NET_TRIE_NODES];
static uint32_t g_trie_cnt;

// Parsed packet metadata
typedef struct {
  uint32_t src_ip;
  uint32_t dst_ip;
  uint16_t src_port;
  uint16_t dst_port;
  uint16_t vlan_id;
  uint16_t l3_off;
  uint16_t l4_off;
  uint8_t  proto;
  uint8_t  dscp;
  uint8_t  ttl;
  uint8_t  tcp_flags;
  uint8_t  vlan_tags;
  uint8_t  valid_ip;
} PktMeta;

// 4-class QoS Ring Buffers
typedef struct {
  uint16_t ring[NET_QOS_CAP];
  uint8_t  head;
  uint8_t  tail;
  uint8_t  count;
  uint8_t  drops;
} QosRing;

static QosRing g_qos[NET_QOS_QUEUES];

// Real RFC 1071 16-bit one's-complement IPv4 header checksum
static uint16_t ipv4_checksum(const uint8_t *hdr, size_t len) {
  uint32_t sum = 0u;
  for (size_t i = 0; i < len; i += 2u) {
    sum += (uint32_t)stress_ld16be(hdr + i);
  }
  while (sum >> 16) sum = (sum & 0xFFFFu) + (sum >> 16);
  return (uint16_t)(~sum & 0xFFFFu);
}

// Build LPM Trie with 48 realistic CIDR prefixes (/8 through /32)
static void lpm_insert(uint32_t prefix, uint32_t plen, int16_t nh, uint8_t port) {
  int32_t cur = 0;
  for (uint32_t b = 0; b < plen; ++b) {
    uint32_t bit = (prefix >> (31u - b)) & 1u;
    int16_t nxt = g_trie[cur].child[bit];
    if (nxt < 0) {
      if (g_trie_cnt >= NET_TRIE_NODES) return;
      nxt = (int16_t)g_trie_cnt++;
      g_trie[nxt].child[0] = -1;
      g_trie[nxt].child[1] = -1;
      g_trie[nxt].next_hop = -1;
      g_trie[nxt].out_port = 0u;
      g_trie[nxt].flags = 0u;
      g_trie[cur].child[bit] = nxt;
    }
    cur = nxt;
  }
  g_trie[cur].next_hop = nh;
  g_trie[cur].out_port = port;
  g_trie[cur].flags = (uint8_t)(plen & 0x3Fu);
}

__attribute__((noinline))
static void lpm_build_table(void) {
  g_trie_cnt = 1u;
  g_trie[0].child[0] = -1;
  g_trie[0].child[1] = -1;
  g_trie[0].next_hop = 0;  // default route /0 -> nh 0, port 0
  g_trie[0].out_port = 0u;
  g_trie[0].flags = 0u;

  static const struct { uint32_t pfx; uint8_t len; uint8_t port; } kRoutes[24] = {
      {0x0A000000u, 8u,  1u}, {0x0A100000u, 12u, 2u}, {0x0A102000u, 20u, 3u},
      {0x0A102040u, 26u, 4u}, {0x0A200000u, 12u, 5u}, {0x0A208000u, 17u, 6u},
      {0xAC100000u, 12u, 2u}, {0xAC104000u, 18u, 3u}, {0xAC110000u, 16u, 4u},
      {0xAC112200u, 24u, 7u}, {0xC0A80000u, 16u, 1u}, {0xC0A80100u, 24u, 2u},
      {0xC0A80180u, 25u, 5u}, {0xC0A80200u, 24u, 6u}, {0xC0A80A00u, 23u, 7u},
      {0xC6120000u, 15u, 3u}, {0xC6120400u, 22u, 4u}, {0xC6120420u, 27u, 5u},
      {0xCB007100u, 24u, 6u}, {0xCB007110u, 28u, 7u}, {0x08080800u, 24u, 1u},
      {0x08080808u, 32u, 2u}, {0x01010100u, 24u, 3u}, {0x01010101u, 32u, 4u},
  };
  for (uint32_t i = 0; i < 24u; ++i) {
    lpm_insert(kRoutes[i].pfx, kRoutes[i].len, (int16_t)(i + 1u), kRoutes[i].port);
  }
}

__attribute__((noinline))
static int16_t lpm_lookup(uint32_t ip, uint8_t *out_port) {
  int32_t cur = 0;
  int16_t best_nh = g_trie[0].next_hop;
  uint8_t best_port = g_trie[0].out_port;
  for (uint32_t b = 0; b < 32u; ++b) {
    uint32_t bit = (ip >> (31u - b)) & 1u;
    int16_t nxt = g_trie[cur].child[bit];
    if (nxt < 0) break;
    cur = nxt;
    if (g_trie[cur].next_hop >= 0) {
      best_nh = g_trie[cur].next_hop;
      best_port = g_trie[cur].out_port;
    }
  }
  *out_port = best_port;
  return best_nh;
}

// 5A: Generate synthetic L2/VLAN/IPv4/TCP/UDP burst traffic with valid checksums & FCS
__attribute__((noinline))
static void net_gen_burst(void) {
  static const uint32_t kDstBases[8] = {
      0x0A102055u, 0x0A208123u, 0xAC112233u, 0xC0A80199u,
      0xC6120425u, 0xCB007117u, 0x08080808u, 0x64401234u,
  };
  uint32_t rng = 0xE74E2026u;

  for (uint32_t p = 0; p < NET_MAX_PKTS; ++p) {
    uint8_t *f = g_pkt_pool + p * NET_PKT_STRIDE;
    stress_memset(f, 0, NET_PKT_STRIDE);

    // Dst MAC + Src MAC
    f[0] = 0x02u; f[1] = 0x10u; f[2] = 0x20u; f[3] = 0x30u; f[4] = 0x40u; f[5] = (uint8_t)p;
    f[6] = 0x02u; f[7] = 0xAAu; f[8] = 0xBBu; f[9] = 0xCCu; f[10] = (uint8_t)(p >> 2); f[11] = (uint8_t)(p * 3u);
    size_t off = 12u;

    // Mix plain Ethernet, 802.1Q VLAN, and double-tagged QinQ frames
    uint32_t tag_mode = p % 4u;
    if (tag_mode == 1u || tag_mode == 2u) {
      stress_st16be(f + off, 0x8100u);
      uint16_t pcp = (uint16_t)((p & 7u) << 13);
      uint16_t vid = (uint16_t)(100u + (p % 12u));
      stress_st16be(f + off + 2u, pcp | vid);
      off += 4u;
    } else if (tag_mode == 3u) {
      stress_st16be(f + off, 0x88A8u);
      stress_st16be(f + off + 2u, (uint16_t)(((p & 3u) << 13) | 400u));
      stress_st16be(f + off + 4u, 0x8100u);
      stress_st16be(f + off + 6u, (uint16_t)(200u + (p & 15u)));
      off += 8u;
    }

    // Every 16th frame is non-IPv4 (ARP 0x0806)
    if ((p & 15u) == 15u) {
      stress_st16be(f + off, 0x0806u);
      off += 2u;
      for (size_t k = 0; k < 46u; ++k) f[off++] = (uint8_t)(stress_xorshift32(&rng) & 0xFFu);
    } else {
      stress_st16be(f + off, 0x0800u);
      off += 2u;
      size_t ip_off = off;
      uint8_t ihl_words = ((p % 7u) == 0u) ? 6u : 5u;  // 24B IP options on ~14% of packets
      size_t ip_hlen = (size_t)ihl_words * 4u;
      size_t l4_len = 20u + (p & 31u);
      uint16_t tot_len = (uint16_t)(ip_hlen + l4_len);

      f[ip_off + 0u] = (uint8_t)(0x40u | ihl_words);
      f[ip_off + 1u] = (uint8_t)(((p * 5u) & 63u) << 2);  // DSCP
      stress_st16be(f + ip_off + 2u, tot_len);
      stress_st16be(f + ip_off + 4u, (uint16_t)(0x1000u + p));
      stress_st16be(f + ip_off + 6u, 0x4000u);  // DF
      f[ip_off + 8u] = (uint8_t)((p % 11u == 0u) ? 1u : (32u + (p & 31u)));  // TTL (some TTL=1!)
      uint8_t proto = (p & 1u) ? 6u : 17u;  // TCP or UDP
      f[ip_off + 9u] = proto;
      stress_st16be(f + ip_off + 10u, 0u);
      uint32_t src_ip = 0x0A010000u | (stress_xorshift32(&rng) & 0xFFFFu);
      uint32_t dst_ip = kDstBases[p & 7u] ^ ((stress_xorshift32(&rng) & 0x3Fu));
      stress_st32be(f + ip_off + 12u, src_ip);
      stress_st32be(f + ip_off + 16u, dst_ip);
      if (ihl_words == 6u) stress_st32be(f + ip_off + 20u, 0x01010101u);  // NOP options
      uint16_t csum = ipv4_checksum(f + ip_off, ip_hlen);
      stress_st16be(f + ip_off + 10u, csum);
      off += ip_hlen;

      // L4 TCP/UDP header + deterministic payload
      uint16_t sport = (uint16_t)(1024u + (stress_xorshift32(&rng) & 0x3FFFu));
      static const uint16_t kPorts[8] = {80u, 443u, 22u, 53u, 8080u, 23u, 5001u, 179u};
      uint16_t dport = kPorts[(p + (stress_xorshift32(&rng) & 3u)) & 7u];
      stress_st16be(f + off, sport);
      stress_st16be(f + off + 2u, dport);
      if (proto == 6u) {
        stress_st32be(f + off + 4u, stress_xorshift32(&rng));
        stress_st32be(f + off + 8u, stress_xorshift32(&rng));
        f[off + 12u] = 0x50u;
        f[off + 13u] = (uint8_t)((p % 5u == 0u) ? 0x02u : 0x18u);  // SYN vs PSH+ACK
      } else {
        stress_st16be(f + off + 4u, (uint16_t)l4_len);
        stress_st16be(f + off + 6u, 0x1234u);
      }
      for (size_t k = 14u; k < l4_len; ++k) {
        f[off + k] = (uint8_t)(stress_xorshift32(&rng) & 0xFFu);
      }
      off += l4_len;
    }

    // Pad to min 60B before 4B FCS
    while (off < 60u) f[off++] = 0u;
    uint32_t fcs = stress_crc32(f, off);
    stress_st32u(f + off, fcs);
    off += 4u;
    g_pkt_len[p] = (uint16_t)off;
  }
}

// 5B: L2/VLAN/L3/L4 Parser + Checksum & Ethernet CRC32 Verifier
__attribute__((noinline))
static bool net_parse_packet(const uint8_t *f, size_t len, PktMeta *m) {
  stress_memset(m, 0, sizeof(*m));
  if (len < 64u) return false;
  // Verify Ethernet FCS CRC32
  uint32_t stored_fcs = stress_ld32u(f + len - 4u);
  if (stress_crc32(f, len - 4u) != stored_fcs) return false;

  size_t off = 12u;
  uint16_t etype = stress_ld16be(f + off);
  off += 2u;
  while ((etype == 0x8100u || etype == 0x88A8u) && m->vlan_tags < 2u && off + 4u <= len) {
    uint16_t tci = stress_ld16be(f + off);
    m->vlan_id = (uint16_t)(tci & 0x0FFFu);
    ++m->vlan_tags;
    etype = stress_ld16be(f + off + 2u);
    off += 4u;
  }
  if (etype != 0x0800u || off + 20u > len - 4u) {
    m->valid_ip = 0u;
    return true;
  }

  uint8_t ver_ihl = f[off];
  if ((ver_ihl >> 4) != 4u) return false;
  size_t ihl = (size_t)(ver_ihl & 0x0Fu) * 4u;
  if (ihl < 20u || off + ihl > len - 4u) return false;
  if (ipv4_checksum(f + off, ihl) != 0u) return false;

  m->valid_ip = 1u;
  m->l3_off = (uint16_t)off;
  m->l4_off = (uint16_t)(off + ihl);
  m->dscp = (uint8_t)(f[off + 1u] >> 2);
  m->ttl = f[off + 8u];
  m->proto = f[off + 9u];
  m->src_ip = stress_ld32be(f + off + 12u);
  m->dst_ip = stress_ld32be(f + off + 16u);

  if (m->l4_off + 8u <= len - 4u) {
    m->src_port = stress_ld16be(f + m->l4_off);
    m->dst_port = stress_ld16be(f + m->l4_off + 2u);
    if (m->proto == 6u && m->l4_off + 14u <= len - 4u) {
      m->tcp_flags = f[m->l4_off + 13u];
    }
  }
  return true;
}

// 5D: eBPF-Style XDP/ACL Packet Filter Bytecode VM
enum {
  BPF_LD_META = 1, BPF_JEQ_K = 2, BPF_JNE_K = 3, BPF_JLE_K = 4,
  BPF_JSET_K  = 5, BPF_AND_K = 6, BPF_RET_K = 7
};

enum {
  XDP_DROP = 0, XDP_PASS = 1, XDP_TX = 2, XDP_REDIRECT = 3
};

typedef struct {
  uint8_t  op;
  uint8_t  jt;
  uint8_t  jf;
  uint8_t  field;
  uint32_t k;
} XdpInsn;

// Deterministic XDP/ACL policy program:
//  - Non-IPv4 -> XDP_PASS (control plane)
//  - TTL <= 1 -> XDP_DROP
//  - Telnet dst_port == 23 -> XDP_DROP
//  - DNS UDP port 53 or HTTPS 443 -> XDP_REDIRECT (fast path)
//  - TCP SYN (flag 0x02) on port 22 -> XDP_TX (rate-limit / hairpin)
//  - Default -> XDP_REDIRECT
static const XdpInsn kXdpProg[16] = {
    {BPF_LD_META, 0, 0, 0, 0u},      // 0: r0 = valid_ip
    {BPF_JEQ_K,   0, 1, 0, 0u},      // 1: if valid_ip == 0 -> PC 2 else PC 3
    {BPF_RET_K,   0, 0, 0, XDP_PASS},
    {BPF_LD_META, 0, 0, 1, 0u},      // 3: r0 = ttl
    {BPF_JLE_K,   0, 1, 0, 1u},      // 4: if ttl <= 1 -> PC 5 (DROP) else PC 6
    {BPF_RET_K,   0, 0, 0, XDP_DROP},
    {BPF_LD_META, 0, 0, 2, 0u},      // 6: r0 = dst_port
    {BPF_JEQ_K,   0, 1, 0, 23u},     // 7: if dst_port == 23 -> DROP
    {BPF_RET_K,   0, 0, 0, XDP_DROP},
    {BPF_JEQ_K,   5, 0, 0, 443u},    // 9: if dst_port == 443 -> PC 15 (REDIRECT)
    {BPF_JNE_K,   4, 0, 0, 22u},     // 10: if dst_port != 22 -> PC 15 (REDIRECT)
    {BPF_LD_META, 0, 0, 3, 0u},      // 11: r0 = proto
    {BPF_JNE_K,   2, 0, 0, 6u},      // 12: if proto != TCP -> PC 15
    {BPF_LD_META, 0, 0, 4, 0u},      // 13: r0 = tcp_flags
    {BPF_JSET_K,  0, 0, 0, 0x02u},   // 14: if SYN -> fallthrough? Jump handled below
    {BPF_RET_K,   0, 0, 0, XDP_REDIRECT},
};

__attribute__((noinline))
static uint32_t net_xdp_eval(const PktMeta *m) {
  uint32_t r0 = 0u;
  uint32_t pc = 0u;
  for (uint32_t step = 0; step < 32u && pc < 16u; ++step) {
    const XdpInsn *in = &kXdpProg[pc];
    switch (in->op) {
      case BPF_LD_META:
        if      (in->field == 0u) r0 = m->valid_ip;
        else if (in->field == 1u) r0 = m->ttl;
        else if (in->field == 2u) r0 = m->dst_port;
        else if (in->field == 3u) r0 = m->proto;
        else                      r0 = m->tcp_flags;
        ++pc;
        break;
      case BPF_JEQ_K:
        pc += 1u + ((r0 == in->k) ? in->jt : in->jf);
        break;
      case BPF_JNE_K:
        pc += 1u + ((r0 != in->k) ? in->jt : in->jf);
        break;
      case BPF_JLE_K:
        pc += 1u + ((r0 <= in->k) ? in->jt : in->jf);
        break;
      case BPF_JSET_K:
        if ((r0 & in->k) != 0u) return XDP_TX;
        pc += 1u;
        break;
      case BPF_AND_K:
        r0 &= in->k;
        ++pc;
        break;
      case BPF_RET_K:
        return in->k;
      default:
        return XDP_DROP;
    }
  }
  return XDP_DROP;
}

static void qos_enqueue(uint32_t qid, uint16_t pkt_idx) {
  QosRing *q = &g_qos[qid & 3u];
  if (q->count >= NET_QOS_CAP) {
    ++q->drops;
    return;
  }
  q->ring[q->tail] = pkt_idx;
  q->tail = (uint8_t)((q->tail + 1u) & (NET_QOS_CAP - 1u));
  ++q->count;
}

static bool qos_dequeue(uint32_t qid, uint16_t *out_idx) {
  QosRing *q = &g_qos[qid & 3u];
  if (q->count == 0u) return false;
  *out_idx = q->ring[q->head];
  q->head = (uint8_t)((q->head + 1u) & (NET_QOS_CAP - 1u));
  --q->count;
  return true;
}

// Forward packet out of QoS ring: decrement TTL, update IPv4 checksum, rewrite MAC, recompute FCS
__attribute__((noinline))
static uint32_t net_egress_forward(uint16_t idx, uint8_t out_port, uint16_t l3_off) {
  uint8_t *f = g_pkt_pool + (size_t)idx * NET_PKT_STRIDE;
  size_t len = g_pkt_len[idx];
  // Rewrite Dst MAC with next-hop port ID
  f[0] = 0x06u; f[5] = (uint8_t)(0x80u | out_port);
  // Decrement TTL and incrementally update RFC 1624 IPv4 checksum
  uint8_t old_ttl = f[l3_off + 8u];
  uint8_t new_ttl = (old_ttl > 1u) ? (uint8_t)(old_ttl - 1u) : 1u;
  f[l3_off + 8u] = new_ttl;
  uint16_t old_csum = stress_ld16be(f + l3_off + 10u);
  uint32_t c = (uint32_t)(~old_csum & 0xFFFFu) + (uint32_t)((uint16_t)(~((uint16_t)old_ttl << 8)) & 0xFFFFu) +
               ((uint32_t)new_ttl << 8);
  while (c >> 16) c = (c & 0xFFFFu) + (c >> 16);
  uint16_t new_csum = (uint16_t)(~c & 0xFFFFu);
  stress_st16be(f + l3_off + 10u, new_csum);
  // Verify incremental checksum matches full RFC 1071 recomputation!
  size_t ihl = (size_t)(f[l3_off] & 0x0Fu) * 4u;
  if (ipv4_checksum(f + l3_off, ihl) != 0u) return 0u;
  // Recompute outgoing Ethernet CRC32 FCS
  uint32_t new_fcs = stress_crc32(f, len - 4u);
  stress_st32u(f + len - 4u, new_fcs);
  return new_fcs;
}

__attribute__((noinline))
uint64_t wl_net_switch_run(void) {
  lpm_build_table();
  net_gen_burst();
  stress_memset(g_qos, 0, sizeof(g_qos));

  static uint8_t  pkt_port[NET_MAX_PKTS];
  static uint16_t pkt_l3[NET_MAX_PKTS];
  uint32_t cnt_drop = 0u, cnt_pass = 0u, cnt_tx = 0u, cnt_redir = 0u;
  uint64_t sig = stress_sig_init();

  // Process burst in 2 waves of 40 packets so QoS ring buffers fill & drain realistically
  for (uint32_t wave = 0; wave < 2u; ++wave) {
    uint32_t start = wave * 40u;
    for (uint32_t p = start; p < start + 40u; ++p) {
      PktMeta m;
      if (!net_parse_packet(g_pkt_pool + p * NET_PKT_STRIDE, g_pkt_len[p], &m)) {
        return 0ULL;  // generated valid frames must parse cleanly!
      }
      uint32_t act = net_xdp_eval(&m);
      if (act == XDP_DROP) {
        ++cnt_drop;
      } else if (act == XDP_PASS) {
        ++cnt_pass;
      } else if (act == XDP_TX) {
        ++cnt_tx;
      } else {
        ++cnt_redir;
        uint8_t oport = 0u;
        int16_t nh = lpm_lookup(m.dst_ip, &oport);
        pkt_port[p] = oport;
        pkt_l3[p] = m.l3_off;
        uint32_t qid = (m.dscp >> 4) & 3u;
        qos_enqueue(qid, (uint16_t)p);
        sig = stress_sig_u64(sig, ((uint64_t)(uint16_t)nh << 16) | oport | ((uint64_t)m.vlan_id << 32));
      }
    }

    // Weighted Round-Robin drain (weights 4:3:2:1 across Q3..Q0)
    static const uint32_t kWeights[4] = {1u, 2u, 3u, 4u};
    bool any = true;
    while (any) {
      any = false;
      for (int q = 3; q >= 0; --q) {
        for (uint32_t w = 0; w < kWeights[q]; ++w) {
          uint16_t idx = 0u;
          if (!qos_dequeue((uint32_t)q, &idx)) break;
          any = true;
          uint32_t out_fcs = net_egress_forward(idx, pkt_port[idx], pkt_l3[idx]);
          if (out_fcs == 0u) return 0ULL;
          sig = stress_sig_u64(sig, ((uint64_t)idx << 32) | out_fcs);
        }
      }
    }
  }

  uint64_t stats = ((uint64_t)cnt_drop << 48) | ((uint64_t)cnt_pass << 32) |
                   ((uint64_t)cnt_tx << 16) | cnt_redir;
  sig = stress_sig_u64(sig, stats);
  for (uint32_t q = 0; q < NET_QOS_QUEUES; ++q) {
    sig = stress_sig_u64(sig, g_qos[q].drops);
  }
  return sig;
}
