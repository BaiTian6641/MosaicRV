// SPDX-License-Identifier: Apache-2.0
// Wave 17 Stress Workload 1: `spec_like` (SPECint-Style Composite)
//   1A. MCF-style irregular pointer-chasing network simplex pricing & tree walk
//   1B. Recursive-descent AST parser & post-order evaluator (RAS/call-stack stress)
//   1C. Branchy open-addressing hash table + shell-sort + unpredictable binary search
//   1D. 16x16 integer matrix multiply + 3x3 2D convolution kernel
#include "stress_common.h"

// ============================================================================
// 1A: MCF-style Irregular Pointer-Chasing Graph Walk & Pricing
// ============================================================================
#define MCF_NODES 128u
#define MCF_ARCS  384u

typedef struct McfNode {
  struct McfNode *pred;
  struct McfNode *child;
  struct McfNode *sibling;
  int32_t potential;
  int32_t flow;
  uint32_t depth;
  uint32_t id;
  uint32_t first_arc;
} McfNode;

typedef struct McfArc {
  McfNode *tail;
  McfNode *head;
  int32_t cost;
  int32_t flow;
  uint32_t next_out;
  uint32_t ident;
} McfArc;

static McfNode g_mcf_nodes[MCF_NODES];
static McfArc  g_mcf_arcs[MCF_ARCS];

__attribute__((noinline))
static uint64_t spec_mcf_init(uint32_t *rng) {
  for (uint32_t i = 0; i < MCF_NODES; ++i) {
    g_mcf_nodes[i].id = i;
    g_mcf_nodes[i].potential = (int32_t)((stress_xorshift32(rng) & 1023u) - 512u);
    g_mcf_nodes[i].flow = (int32_t)(stress_xorshift32(rng) & 63u);
    g_mcf_nodes[i].pred = (i == 0u) ? (McfNode *)0 : &g_mcf_nodes[(i - 1u) >> 1];
    g_mcf_nodes[i].child = (McfNode *)0;
    g_mcf_nodes[i].sibling = (McfNode *)0;
    g_mcf_nodes[i].depth = 0u;
    g_mcf_nodes[i].first_arc = 0xFFFFFFFFu;
  }
  // Link irregular spanning tree (child / sibling pointers)
  for (uint32_t i = 1; i < MCF_NODES; ++i) {
    uint32_t p = (i * 37u + 13u) % i;
    McfNode *par = &g_mcf_nodes[p];
    g_mcf_nodes[i].pred = par;
    g_mcf_nodes[i].sibling = par->child;
    par->child = &g_mcf_nodes[i];
    g_mcf_nodes[i].depth = par->depth + 1u;
  }
  // Build irregular directed arcs
  for (uint32_t a = 0; a < MCF_ARCS; ++a) {
    uint32_t u = stress_xorshift32(rng) & (MCF_NODES - 1u);
    uint32_t v = (u + 1u + (stress_xorshift32(rng) % (MCF_NODES - 1u))) & (MCF_NODES - 1u);
    g_mcf_arcs[a].tail = &g_mcf_nodes[u];
    g_mcf_arcs[a].head = &g_mcf_nodes[v];
    g_mcf_arcs[a].cost = (int32_t)((stress_xorshift32(rng) & 511u) - 220u);
    g_mcf_arcs[a].flow = (int32_t)(stress_xorshift32(rng) & 15u);
    g_mcf_arcs[a].ident = (a & 1u) ? 1u : 2u;
    g_mcf_arcs[a].next_out = g_mcf_nodes[u].first_arc;
    g_mcf_nodes[u].first_arc = a;
  }
  return (uint64_t)g_mcf_nodes[MCF_NODES - 1u].depth;
}

__attribute__((noinline))
static uint64_t spec_mcf_graph_walk(void) {
  uint32_t rng = 0xCAFEBABEu;
  uint64_t sig = spec_mcf_init(&rng);
  uint32_t cursor = 0u;

  // 24 simplex pricing + pointer-chasing augmentation iterations
  for (uint32_t iter = 0; iter < 24u; ++iter) {
    McfArc *best_arc = (McfArc *)0;
    int32_t best_rc = 0;
    uint32_t scanned = 0u;
    // Price 64 arcs per wave via indirect tail/head pointer dereferences
    for (uint32_t k = 0; k < 64u; ++k) {
      uint32_t idx = (cursor + k * 5u) % MCF_ARCS;
      McfArc *a = &g_mcf_arcs[idx];
      int32_t rc = a->cost - a->tail->potential + a->head->potential;
      if (a->ident == 1u) {
        if (rc < best_rc) {
          best_rc = rc;
          best_arc = a;
        }
      } else {
        if (-rc < best_rc) {
          best_rc = -rc;
          best_arc = a;
        }
      }
      ++scanned;
    }
    cursor = (cursor + 29u) % MCF_ARCS;

    if (best_arc != (McfArc *)0) {
      int32_t delta = (best_rc < -128) ? 7 : ((best_rc < -32) ? 3 : 1);
      best_arc->flow += delta;
      best_arc->ident = (best_arc->ident == 1u) ? 2u : 1u;

      // Irregular pointer-chase up tree from tail & head to LCA
      McfNode *u = best_arc->tail;
      McfNode *v = best_arc->head;
      uint32_t hops = 0u;
      while (u != v && hops < 32u) {
        if (u->depth >= v->depth && u->pred != (McfNode *)0) {
          u->flow += delta;
          u->potential += (best_rc >> 3);
          u = u->pred;
        } else if (v->pred != (McfNode *)0) {
          v->flow -= delta;
          v->potential -= (best_rc >> 3);
          v = v->pred;
        } else {
          break;
        }
        ++hops;
      }
      // Walk subtree children via child/sibling pointer chain
      McfNode *cur = best_arc->head->child;
      int32_t sub_acc = 0;
      uint32_t visited = 0u;
      while (cur != (McfNode *)0 && visited < 16u) {
        cur->potential += (delta ^ (int32_t)visited);
        sub_acc += cur->potential + cur->flow;
        cur = (cur->child != (McfNode *)0 && (visited & 1u) == 0u)
                  ? cur->child
                  : cur->sibling;
        ++visited;
      }
      sig = stress_sig_u64(sig, (uint64_t)(uint32_t)(best_rc ^ sub_acc));
      sig = stress_sig_u64(sig, ((uint64_t)hops << 16) | visited | ((uint64_t)scanned << 32));
    }
  }
  for (uint32_t i = 0; i < MCF_NODES; ++i) {
    sig = stress_sig_u64(sig, ((uint64_t)(uint32_t)g_mcf_nodes[i].potential << 32) |
                                  (uint32_t)g_mcf_nodes[i].flow);
  }
  return sig;
}

// ============================================================================
// 1B: State-Machine Tokenizer & Recursive-Descent AST Parser + Evaluator
// ============================================================================
enum {
  TOK_EOF = 0, TOK_NUM, TOK_VAR, TOK_ADD, TOK_SUB, TOK_MUL,
  TOK_XOR, TOK_AND, TOK_LPAREN, TOK_RPAREN, TOK_QMARK, TOK_COLON, TOK_GT
};

typedef struct {
  uint8_t kind;
  int32_t val;
} Token;

enum {
  AST_NUM = 0, AST_VAR, AST_BIN, AST_TERN
};

typedef struct {
  uint8_t kind;
  uint8_t op;
  int32_t imm;
  uint16_t a;
  uint16_t b;
  uint16_t c;
} AstNode;

static Token   g_toks[64];
static AstNode g_ast[64];
static uint32_t g_tok_pos;
static uint32_t g_tok_cnt;
static uint32_t g_ast_cnt;

__attribute__((noinline))
static void ast_tokenize(const char *s) {
  g_tok_cnt = 0u;
  uint32_t i = 0u;
  while (s[i] != '\0' && g_tok_cnt < 62u) {
    char ch = s[i];
    if (ch == ' ') { ++i; continue; }
    if (ch >= '0' && ch <= '9') {
      int32_t v = 0;
      while (s[i] >= '0' && s[i] <= '9') {
        v = v * 10 + (int32_t)(s[i] - '0');
        ++i;
      }
      g_toks[g_tok_cnt].kind = TOK_NUM;
      g_toks[g_tok_cnt].val = v;
      ++g_tok_cnt;
    } else if (ch >= 'a' && ch <= 'h') {
      g_toks[g_tok_cnt].kind = TOK_VAR;
      g_toks[g_tok_cnt].val = (int32_t)(ch - 'a');
      ++g_tok_cnt;
      ++i;
    } else {
      uint8_t k = TOK_EOF;
      switch (ch) {
        case '+': k = TOK_ADD; break;
        case '-': k = TOK_SUB; break;
        case '*': k = TOK_MUL; break;
        case '^': k = TOK_XOR; break;
        case '&': k = TOK_AND; break;
        case '(': k = TOK_LPAREN; break;
        case ')': k = TOK_RPAREN; break;
        case '?': k = TOK_QMARK; break;
        case ':': k = TOK_COLON; break;
        case '>': k = TOK_GT; break;
        default: break;
      }
      g_toks[g_tok_cnt].kind = k;
      g_toks[g_tok_cnt].val = 0;
      ++g_tok_cnt;
      ++i;
    }
  }
  g_toks[g_tok_cnt].kind = TOK_EOF;
  g_toks[g_tok_cnt].val = 0;
  g_tok_pos = 0u;
  g_ast_cnt = 0u;
}

static uint16_t ast_alloc(uint8_t kind, uint8_t op, int32_t imm,
                          uint16_t a, uint16_t b, uint16_t c) {
  uint16_t id = (uint16_t)g_ast_cnt;
  if (g_ast_cnt < 63u) ++g_ast_cnt;
  g_ast[id].kind = kind;
  g_ast[id].op = op;
  g_ast[id].imm = imm;
  g_ast[id].a = a;
  g_ast[id].b = b;
  g_ast[id].c = c;
  return id;
}

static uint16_t parse_ternary(void);

__attribute__((noinline))
static uint16_t parse_primary(void) {
  Token t = g_toks[g_tok_pos];
  if (t.kind == TOK_NUM) {
    ++g_tok_pos;
    return ast_alloc(AST_NUM, 0, t.val, 0, 0, 0);
  }
  if (t.kind == TOK_VAR) {
    ++g_tok_pos;
    return ast_alloc(AST_VAR, 0, t.val, 0, 0, 0);
  }
  if (t.kind == TOK_LPAREN) {
    ++g_tok_pos;
    uint16_t inner = parse_ternary();
    if (g_toks[g_tok_pos].kind == TOK_RPAREN) ++g_tok_pos;
    return inner;
  }
  return ast_alloc(AST_NUM, 0, 0, 0, 0, 0);
}

__attribute__((noinline))
static uint16_t parse_mul(void) {
  uint16_t lhs = parse_primary();
  while (g_toks[g_tok_pos].kind == TOK_MUL || g_toks[g_tok_pos].kind == TOK_AND) {
    uint8_t op = g_toks[g_tok_pos++].kind;
    uint16_t rhs = parse_primary();
    lhs = ast_alloc(AST_BIN, op, 0, lhs, rhs, 0);
  }
  return lhs;
}

__attribute__((noinline))
static uint16_t parse_add(void) {
  uint16_t lhs = parse_mul();
  while (g_toks[g_tok_pos].kind == TOK_ADD || g_toks[g_tok_pos].kind == TOK_SUB ||
         g_toks[g_tok_pos].kind == TOK_XOR) {
    uint8_t op = g_toks[g_tok_pos++].kind;
    uint16_t rhs = parse_mul();
    lhs = ast_alloc(AST_BIN, op, 0, lhs, rhs, 0);
  }
  return lhs;
}

__attribute__((noinline))
static uint16_t parse_cmp(void) {
  uint16_t lhs = parse_add();
  if (g_toks[g_tok_pos].kind == TOK_GT) {
    ++g_tok_pos;
    uint16_t rhs = parse_add();
    lhs = ast_alloc(AST_BIN, TOK_GT, 0, lhs, rhs, 0);
  }
  return lhs;
}

__attribute__((noinline))
static uint16_t parse_ternary(void) {
  uint16_t cond = parse_cmp();
  if (g_toks[g_tok_pos].kind == TOK_QMARK) {
    ++g_tok_pos;
    uint16_t t_br = parse_ternary();
    if (g_toks[g_tok_pos].kind == TOK_COLON) ++g_tok_pos;
    uint16_t f_br = parse_ternary();
    return ast_alloc(AST_TERN, 0, 0, cond, t_br, f_br);
  }
  return cond;
}

__attribute__((noinline))
static int32_t eval_ast(uint16_t id, const int32_t vars[8]) {
  const AstNode *n = &g_ast[id];
  if (n->kind == AST_NUM) return n->imm;
  if (n->kind == AST_VAR) return vars[n->imm & 7];
  if (n->kind == AST_TERN) {
    int32_t cv = eval_ast(n->a, vars);
    return cv ? eval_ast(n->b, vars) : eval_ast(n->c, vars);
  }
  int32_t lv = eval_ast(n->a, vars);
  int32_t rv = eval_ast(n->b, vars);
  switch (n->op) {
    case TOK_ADD: return (int32_t)((uint32_t)lv + (uint32_t)rv);
    case TOK_SUB: return (int32_t)((uint32_t)lv - (uint32_t)rv);
    case TOK_MUL: return (int32_t)((uint32_t)lv * (uint32_t)rv);
    case TOK_XOR: return (int32_t)((uint32_t)lv ^ (uint32_t)rv);
    case TOK_AND: return (int32_t)((uint32_t)lv & (uint32_t)rv);
    case TOK_GT:  return (lv > rv) ? 1 : 0;
    default:      return 0;
  }
}

__attribute__((noinline))
static uint64_t spec_ast_parse_eval(void) {
  static const char *const kExprs[6] = {
      "((a*3+b)^7)>(c+12)?(d*5-e):(f&31)+g*2+h",
      "(a+b)*(c-d)>e?((f^g)*3+11):((h&15)*7-a)",
      "(a&7)>3?(b*c+d^e):(f+g*h-19)",
      "((a+1)*(b+2)-(c*3))>40?(d^e^f):(g*5+h*3)",
      "(a>b)?((c>d)?(e*3+f):(g*2-h)):((e>f)?(a^c):(b+d*7))",
      "(((a^b)+c)*3)>((d&63)+e*2)?(f*h-g):(a+b+c+d)",
  };
  uint64_t sig = stress_sig_init();
  int32_t vars[8];
  uint32_t rng = 0x12345678u;

  for (uint32_t e = 0; e < 6u; ++e) {
    ast_tokenize(kExprs[e]);
    uint16_t root = parse_ternary();
    for (uint32_t trial = 0; trial < 24u; ++trial) {
      for (int v = 0; v < 8; ++v) {
        vars[v] = (int32_t)(stress_xorshift32(&rng) & 127u) - 32;
      }
      int32_t res = eval_ast(root, vars);
      sig = stress_sig_u64(sig, (uint64_t)(uint32_t)res);
    }
  }
  return sig;
}

// ============================================================================
// 1C: Branchy Open-Addressing Hash Table + Shell Sort + Binary Search
// ============================================================================
#define HT_CAP 512u
#define BS_N   256u

static uint32_t g_ht_key[HT_CAP];
static uint32_t g_ht_val[HT_CAP];
static uint8_t  g_ht_used[HT_CAP];
static uint32_t g_bs_keys[BS_N];
static uint32_t g_bs_vals[BS_N];

__attribute__((noinline))
static uint64_t spec_hash_bsearch(void) {
  stress_memset(g_ht_used, 0, sizeof(g_ht_used));
  uint32_t rng = 0x9E3779B9u;

  // Insert 256 keys with quadratic probing
  for (uint32_t i = 0; i < BS_N; ++i) {
    uint32_t key = (stress_xorshift32(&rng) & 0x00FFFFFFu) | 1u;
    uint32_t val = (i * 2654435761u) ^ key;
    g_bs_keys[i] = key;
    g_bs_vals[i] = val;
    uint32_t h = (key * 0x9E3779B1u) >> 23;
    for (uint32_t step = 0; step < HT_CAP; ++step) {
      uint32_t slot = (h + ((step * (step + 1u)) >> 1)) & (HT_CAP - 1u);
      if (!g_ht_used[slot] || g_ht_key[slot] == key) {
        g_ht_used[slot] = 1u;
        g_ht_key[slot] = key;
        g_ht_val[slot] = val;
        break;
      }
    }
  }

  // 512 mixed hit/miss hash probes
  uint64_t sig = stress_sig_init();
  uint32_t hits = 0u;
  for (uint32_t q = 0; q < 512u; ++q) {
    uint32_t key = (q & 1u) ? g_bs_keys[(q * 73u) & (BS_N - 1u)]
                            : ((stress_xorshift32(&rng) & 0x00FFFFFFu) | 1u);
    uint32_t h = (key * 0x9E3779B1u) >> 23;
    uint32_t found_v = 0u;
    for (uint32_t step = 0; step < 32u; ++step) {
      uint32_t slot = (h + ((step * (step + 1u)) >> 1)) & (HT_CAP - 1u);
      if (!g_ht_used[slot]) break;
      if (g_ht_key[slot] == key) {
        found_v = g_ht_val[slot];
        ++hits;
        break;
      }
    }
    sig = stress_sig_u64(sig, found_v ^ q);
  }

  // Shell sort g_bs_keys / g_bs_vals
  for (uint32_t gap = BS_N >> 1; gap > 0u; gap >>= 1) {
    for (uint32_t i = gap; i < BS_N; ++i) {
      uint32_t tk = g_bs_keys[i];
      uint32_t tv = g_bs_vals[i];
      uint32_t j = i;
      while (j >= gap && g_bs_keys[j - gap] > tk) {
        g_bs_keys[j] = g_bs_keys[j - gap];
        g_bs_vals[j] = g_bs_vals[j - gap];
        j -= gap;
      }
      g_bs_keys[j] = tk;
      g_bs_vals[j] = tv;
    }
  }

  // 512 unpredictable binary searches (50/50 branch-mispredict torture!)
  for (uint32_t q = 0; q < 512u; ++q) {
    uint32_t target = (q & 3u)
                          ? g_bs_keys[stress_xorshift32(&rng) & (BS_N - 1u)]
                          : (stress_xorshift32(&rng) & 0x00FFFFFFu);
    uint32_t lo = 0u, hi = BS_N;
    while (lo < hi) {
      uint32_t mid = (lo + hi) >> 1;
      if (g_bs_keys[mid] < target) lo = mid + 1u;
      else hi = mid;
    }
    uint32_t res = (lo < BS_N && g_bs_keys[lo] == target) ? g_bs_vals[lo] : (lo ^ 0x55AAu);
    sig = stress_sig_u64(sig, res);
  }
  return stress_sig_u64(sig, hits);
}

// ============================================================================
// 1D: Small 16x16 Integer Matrix Multiply + 3x3 2D Integer Filter
// ============================================================================
static int32_t g_mat_a[16][16];
static int32_t g_mat_b[16][16];
static int32_t g_mat_c[16][16];

__attribute__((noinline))
static uint64_t spec_int_matmul(void) {
  uint32_t rng = 0x517CC1B7u;
  for (uint32_t r = 0; r < 16u; ++r) {
    for (uint32_t c = 0; c < 16u; ++c) {
      g_mat_a[r][c] = (int32_t)(stress_xorshift32(&rng) & 255u) - 128;
      g_mat_b[r][c] = (int32_t)(stress_xorshift32(&rng) & 255u) - 128;
    }
  }
  for (uint32_t i = 0; i < 16u; ++i) {
    for (uint32_t j = 0; j < 16u; ++j) {
      int32_t sum = 0;
      for (uint32_t k = 0; k < 16u; ++k) {
        sum += g_mat_a[i][k] * g_mat_b[k][j];
      }
      g_mat_c[i][j] = sum;
    }
  }
  uint64_t sig = stress_sig_init();
  for (uint32_t r = 1; r < 15u; ++r) {
    for (uint32_t c = 1; c < 15u; ++c) {
      int32_t gx = -g_mat_c[r - 1u][c - 1u] + g_mat_c[r - 1u][c + 1u]
                   - 2 * g_mat_c[r][c - 1u] + 2 * g_mat_c[r][c + 1u]
                   - g_mat_c[r + 1u][c - 1u] + g_mat_c[r + 1u][c + 1u];
      int32_t gy = g_mat_c[r - 1u][c - 1u] + 2 * g_mat_c[r - 1u][c] + g_mat_c[r - 1u][c + 1u]
                   - g_mat_c[r + 1u][c - 1u] - 2 * g_mat_c[r + 1u][c] - g_mat_c[r + 1u][c + 1u];
      sig = stress_sig_u64(sig, ((uint64_t)(uint32_t)gx << 32) | (uint32_t)gy);
    }
  }
  return sig;
}

__attribute__((noinline))
uint64_t wl_spec_like_run(void) {
  uint64_t s1 = spec_mcf_graph_walk();
  uint64_t s2 = spec_ast_parse_eval();
  uint64_t s3 = spec_hash_bsearch();
  uint64_t s4 = spec_int_matmul();
  uint64_t sig = stress_sig_init();
  sig = stress_sig_u64(sig, s1);
  sig = stress_sig_u64(sig, s2);
  sig = stress_sig_u64(sig, s3);
  sig = stress_sig_u64(sig, s4);
  return sig;
}
