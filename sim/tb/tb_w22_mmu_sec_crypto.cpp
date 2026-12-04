// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tb_w22_mmu_sec_crypto.cpp -- Comprehensive Wave 22 Track 22-A Verification
//
// Verifies all four Wave 22 RTL subsystems end-to-end:
//   Suite 1: 64-Entry 4-Way Hybrid 4KB/16KB Two-Stage TLB + Hybrid PTW2 +
//            Svadu + Svvptc (`Vmosaic_tlb`)
//            - 4KB Host <-> 16KB Guest AND 16KB Host <-> 4KB Guest walks + V=1 hits
//            - Exact min(vs_level, g_level) superpage caching (VS 2MiB / G 4KB
//              does NOT alias; VS 2MiB / G 2MiB caches 2MiB superpage)
//            - Full 64-entry capacity (16 sets x 4 ways), 0-PTE-read hits,
//              65th-entry eviction, VMID/ASID/TID isolation
//            - Exact HFENCE.VVMA (all / VMID / ASID / VA / global-preserve) and
//              HFENCE.GVMA (all / VMID / GPA) + V=0/V=1 non-interference
//            - Svadu (adue_en_i=1 atomic A/D RAM writeback) vs Svade (adue_en_i=0
//              page fault, 0 writes) + Svvptc (invalid V=0->V=1 without SFENCE)
//   Suite 2: Full Ratified Smepmp (`Vmosaic_pmp`)
//            - Exhaustive 16-row Smepmp Table 2 truth table (M & S/U x R/W/X = 96 checks)
//            - MMWP fail-closed, MML unmatched M-exec deny, RLB lock bypass,
//              MML=1/RLB=0 M-exec write block, and legacy mseccfg=0 compat
//   Suite 3: NIST-Exact Zvkng / Zvksg Vector Crypto & Zkt DIEL (`Vmosaic_vec_crypto`)
//            - FIPS-197 Appendix C.1 AES-128 & C.3 AES-256 full encrypt, decrypt,
//              and hardware key schedule (`vaeskf1`, `vaeskf2`, `vaesz`, `vaesem/ef`, `vaesdm/df`)
//            - NIST SP 800-38D AES-GCM GHASH & GMUL (`vghsh.vv`, `vgmul.vv`)
//            - NIST FIPS-180-4 SHA-256 (1-block & 2-block) & SHA-512 (256-bit LMUL=2)
//            - GB/T 32907 SM4 32-round official vector (`vsm4r.vv`) + SM3 (`vsm3c.vi`)
//            - Zkt DIEL constant 2-cycle latency across all 16 ops (zero vs dense)
//   Suite 4: Full Zicfilp & Memory-Backed Zicfiss (`Vmosaic_cfi_unit`)
//            - Zicfilp ELP / LPAD / label mismatch / trap PELP save-restore
//            - Memory-backed Zicfiss (`ss_bus_en_i=1`): SSPUSH, SSPOPCHK match &
//              ROP mismatch (scause=18,tval=3), SSAMOSWAP.D atomic swap,
//              misaligned fault (6), bus access fault (7), non-SS PTE fault (15)
// ============================================================================

#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <unordered_map>
#include <vector>

#include "verilated.h"
#include "Vmosaic_tlb.h"
#include "Vmosaic_pmp.h"
#include "Vmosaic_vec_crypto.h"
#include "Vmosaic_cfi_unit.h"

double sc_time_stamp() { return 0.0; }

static int g_pass = 0;
static int g_fail = 0;

#define CHECK(cond, fmt, ...) do {                                             \
    if (cond) {                                                                \
        g_pass++;                                                              \
    } else {                                                                   \
        g_fail++;                                                              \
        std::fprintf(stderr, "[FAIL] " fmt "\n", ##__VA_ARGS__);               \
    }                                                                          \
} while (0)

// ============================================================================
// Suite 1: 64-Entry Hybrid 4KB/16KB Two-Stage TLB + PTW2 + Svadu + Svvptc
// ============================================================================
namespace suite_mmu {

static constexpr uint64_t PTE_V = (1ULL << 0);
static constexpr uint64_t PTE_R = (1ULL << 1);
static constexpr uint64_t PTE_W = (1ULL << 2);
[[maybe_unused]] static constexpr uint64_t PTE_X = (1ULL << 3);
static constexpr uint64_t PTE_U = (1ULL << 4);
static constexpr uint64_t PTE_G = (1ULL << 5);
static constexpr uint64_t PTE_A = (1ULL << 6);
static constexpr uint64_t PTE_D = (1ULL << 7);

static inline uint64_t make_pte(uint64_t pa, uint64_t flags) {
    return ((pa >> 12) << 10) | flags;
}

struct PteMem {
    std::unordered_map<uint64_t, uint64_t> mem;
    uint64_t reads  = 0;
    uint64_t writes = 0;

    void write64(uint64_t pa, uint64_t val) { mem[pa & ~7ULL] = val; }
    uint64_t read64(uint64_t pa) const {
        auto it = mem.find(pa & ~7ULL);
        return (it == mem.end()) ? 0ULL : it->second;
    }
};

struct XlReq {
    uint64_t va         = 0;
    uint8_t  kind       = 0; // 0=load, 1=store, 2=fetch
    uint8_t  priv       = 1; // 0=U, 1=S, 3=M
    uint8_t  satp_mode  = 8; // 8=Sv39, 9=Sv48
    uint64_t satp_ppn   = 0;
    uint16_t satp_asid  = 0;
    uint8_t  v          = 0;
    uint8_t  vsatp_mode = 0;
    uint64_t vsatp_ppn  = 0;
    uint16_t vsatp_asid = 0;
    uint8_t  hgatp_mode = 0;
    uint64_t hgatp_ppn  = 0;
    uint16_t hgatp_vmid = 0;
    uint8_t  tid        = 0;
    uint8_t  tid_tag_en = 0;
    uint8_t  pg16k_en   = 0;
    uint8_t  pg16k_split= 0;
    uint8_t  hs_pg16k   = 0;
    uint8_t  vs_pg16k   = 0;
    uint8_t  g_pg16k    = 0;
    uint8_t  adue_en    = 0;
    uint8_t  vs_adue_en = 0;
    uint8_t  svvptc_en  = 1;
};

struct XlRsp {
    bool     ok       = false;
    uint64_t pa       = 0;
    bool     fault    = false;
    uint8_t  cause    = 0;
    bool     guest    = false;
    uint64_t htval    = 0;
    uint64_t pte_rds  = 0;
    uint64_t pte_wrs  = 0;
};

struct TlbHarness {
    Vmosaic_tlb dut;
    PteMem      ram;
    bool        pend_rsp  = false;
    uint64_t    pend_data = 0;

    void clear_ctrl() {
        dut.xl_req_valid_i         = 0;
        dut.xl_cancel_i            = 0;
        dut.xl_rsp_ready_i         = 1;
        dut.sfence_valid_i         = 0;
        dut.sfence_va_i            = 0;
        dut.sfence_has_va_i        = 0;
        dut.sfence_asid_i          = 0;
        dut.sfence_has_asid_i      = 0;
        dut.satp_write_i           = 0;
        dut.hfence_vvma_valid_i    = 0;
        dut.hfence_vvma_va_i       = 0;
        dut.hfence_vvma_has_va_i   = 0;
        dut.hfence_vvma_asid_i     = 0;
        dut.hfence_vvma_has_asid_i = 0;
        dut.hfence_vvma_vmid_i     = 0;
        dut.hfence_gvma_valid_i    = 0;
        dut.hfence_gvma_gpa_i      = 0;
        dut.hfence_gvma_has_gpa_i  = 0;
        dut.hfence_gvma_vmid_i     = 0;
        dut.hfence_gvma_has_vmid_i = 0;
        dut.tid_flush_valid_i      = 0;
        dut.tid_flush_id_i         = 0;
        dut.pte_req_ready_i        = 1;
        dut.pte_rsp_valid_i        = 0;
        dut.pte_rsp_rdata_i        = 0;
        dut.pte_rsp_fault_i        = 0;
        dut.xl_sum_i               = 0;
        dut.xl_mxr_i               = 0;
        dut.xl_vs_sum_i            = 0;
        dut.xl_vs_mxr_i            = 0;
        dut.xl_pbmte_i             = 1;
        dut.xl_vs_pbmte_i          = 1;
        dut.xl_perm_kind_i         = 3;
    }

    void tick() {
        // Drive pending 1-cycle memory response before posedge
        dut.pte_rsp_valid_i = pend_rsp ? 1 : 0;
        dut.pte_rsp_rdata_i = pend_data;
        dut.pte_rsp_fault_i = 0;
        dut.clk = 0;
        dut.eval();

        bool req_fire = dut.pte_req_valid_o && dut.pte_req_ready_i;
        uint64_t req_addr  = dut.pte_req_addr_o;
        bool     req_we    = dut.pte_req_we_o != 0;
        uint64_t req_wdata = dut.pte_req_wdata_o;

        dut.clk = 1;
        dut.eval();

        if (req_fire) {
            if (req_we) {
                ram.write64(req_addr, req_wdata);
                ram.writes++;
                pend_data = req_wdata;
            } else {
                pend_data = ram.read64(req_addr);
                ram.reads++;
            }
            pend_rsp = true;
        } else {
            pend_rsp = false;
        }
    }

    void reset() {
        clear_ctrl();
        pend_rsp = false;
        dut.rst = 1;
        for (int i = 0; i < 4; ++i) tick();
        dut.rst = 0;
        tick();
    }

    XlRsp translate(const XlReq& r) {
        uint64_t rd0 = ram.reads;
        uint64_t wr0 = ram.writes;
        clear_ctrl();
        dut.xl_va_i          = r.va;
        dut.xl_kind_i        = r.kind;
        dut.xl_priv_i        = r.priv;
        dut.xl_satp_mode_i   = r.satp_mode;
        dut.xl_satp_ppn_i    = r.satp_ppn;
        dut.xl_satp_asid_i   = r.satp_asid;
        dut.xl_v_i           = r.v;
        dut.xl_vsatp_mode_i  = r.vsatp_mode;
        dut.xl_vsatp_ppn_i   = r.vsatp_ppn;
        dut.xl_vsatp_asid_i  = r.vsatp_asid;
        dut.xl_hgatp_mode_i  = r.hgatp_mode;
        dut.xl_hgatp_ppn_i   = r.hgatp_ppn;
        dut.xl_hgatp_vmid_i  = r.hgatp_vmid;
        dut.xl_tid_i         = r.tid;
        dut.tid_tag_en_i     = r.tid_tag_en;
        dut.pg16k_en_i       = r.pg16k_en;
        dut.pg16k_split_en_i = r.pg16k_split;
        dut.hs_pg16k_en_i    = r.hs_pg16k;
        dut.vs_pg16k_en_i    = r.vs_pg16k;
        dut.g_pg16k_en_i     = r.g_pg16k;
        dut.adue_en_i        = r.adue_en;
        dut.vs_adue_en_i     = r.vs_adue_en;
        dut.svvptc_en_i      = r.svvptc_en;

        dut.xl_req_valid_i = 1;
        bool accepted = false;
        XlRsp res;
        for (int cyc = 0; cyc < 200; ++cyc) {
            dut.clk = 0;
            dut.eval();
            if (!accepted && dut.xl_req_ready_o) {
                accepted = true;
            }
            if (dut.xl_rsp_valid_o) {
                res.ok      = true;
                res.pa      = dut.xl_pa_o;
                res.fault   = dut.xl_fault_o != 0;
                res.cause   = dut.xl_cause_o;
                res.guest   = dut.xl_guest_o != 0;
                res.htval   = dut.xl_htval_o;
                tick();
                dut.xl_req_valid_i = 0;
                res.pte_rds = ram.reads  - rd0;
                res.pte_wrs = ram.writes - wr0;
                return res;
            }
            tick();
            if (accepted) dut.xl_req_valid_i = 0;
        }
        dut.xl_req_valid_i = 0;
        return res;
    }

    // Build 3-level Sv39 (4KB) or Sv39-16K (16KB) page table mapping
    void map_sv39_4k(uint64_t root_pa, uint64_t l1_pa, uint64_t l0_pa,
                     uint64_t va, uint64_t target_pa, uint64_t leaf_flags,
                     bool gstage = false, int leaf_level = 0) {
        uint64_t vpn2 = gstage ? ((va >> 30) & 0x7FFULL) : ((va >> 30) & 0x1FFULL);
        uint64_t vpn1 = (va >> 21) & 0x1FFULL;
        uint64_t vpn0 = (va >> 12) & 0x1FFULL;
        if (leaf_level == 2) {
            ram.write64(root_pa + vpn2 * 8, make_pte(target_pa, leaf_flags));
            return;
        }
        ram.write64(root_pa + vpn2 * 8, make_pte(l1_pa, PTE_V));
        if (leaf_level == 1) {
            ram.write64(l1_pa + vpn1 * 8, make_pte(target_pa, leaf_flags));
            return;
        }
        ram.write64(l1_pa + vpn1 * 8, make_pte(l0_pa, PTE_V));
        ram.write64(l0_pa + vpn0 * 8, make_pte(target_pa, leaf_flags));
    }

    void map_sv39_16k(uint64_t root_pa, uint64_t l1_pa, uint64_t l0_pa,
                      uint64_t va, uint64_t target_pa, uint64_t leaf_flags,
                      bool gstage = false, int leaf_level = 0) {
        // 16KB granule: 14-bit offset, L0=[24:14], L1=[35:25], L2=gstage?[40:36]:[38:36]
        uint64_t vpn2 = gstage ? ((va >> 36) & 0x1FULL) : ((va >> 36) & 0x7ULL);
        uint64_t vpn1 = (va >> 25) & 0x7FFULL;
        uint64_t vpn0 = (va >> 14) & 0x7FFULL;
        uint64_t rbase = root_pa & ~0x3FFFULL;
        uint64_t l1b   = l1_pa   & ~0x3FFFULL;
        uint64_t l0b   = l0_pa   & ~0x3FFFULL;
        if (leaf_level == 2) {
            ram.write64(rbase + vpn2 * 8, make_pte(target_pa, leaf_flags));
            return;
        }
        ram.write64(rbase + vpn2 * 8, make_pte(l1b, PTE_V));
        if (leaf_level == 1) {
            ram.write64(l1b + vpn1 * 8, make_pte(target_pa, leaf_flags));
            return;
        }
        ram.write64(l1b + vpn1 * 8, make_pte(l0b, PTE_V));
        ram.write64(l0b + vpn0 * 8, make_pte(target_pa, leaf_flags));
    }

    void pulse_hfence_vvma(uint16_t vmid, bool has_asid, uint16_t asid,
                           bool has_va, uint64_t va) {
        clear_ctrl();
        dut.hfence_vvma_valid_i    = 1;
        dut.hfence_vvma_vmid_i     = vmid;
        dut.hfence_vvma_has_asid_i = has_asid ? 1 : 0;
        dut.hfence_vvma_asid_i     = asid;
        dut.hfence_vvma_has_va_i   = has_va ? 1 : 0;
        dut.hfence_vvma_va_i       = va;
        tick();
        clear_ctrl();
    }

    void pulse_hfence_gvma(bool has_vmid, uint16_t vmid, bool has_gpa, uint64_t gpa) {
        clear_ctrl();
        dut.hfence_gvma_valid_i    = 1;
        dut.hfence_gvma_has_vmid_i = has_vmid ? 1 : 0;
        dut.hfence_gvma_vmid_i     = vmid;
        dut.hfence_gvma_has_gpa_i  = has_gpa ? 1 : 0;
        dut.hfence_gvma_gpa_i      = gpa;
        tick();
        clear_ctrl();
    }

    void pulse_tid_flush(uint8_t tid) {
        clear_ctrl();
        dut.tid_tag_en_i      = 1;
        dut.tid_flush_valid_i = 1;
        dut.tid_flush_id_i    = tid;
        tick();
        clear_ctrl();
    }
};

static void run() {
    std::printf("--- Suite 1: 64-Entry Hybrid 4KB/16KB Two-Stage TLB + PTW2 + Svadu + Svvptc ---\n");
    TlbHarness h;
    h.reset();

    const uint64_t RW_AD  = PTE_V | PTE_R | PTE_W | PTE_A | PTE_D;
    const uint64_t RWU_AD = RW_AD | PTE_U;

    // ------------------------------------------------------------------------
    // 1A. Hybrid 4KB Host (G=4KB) <-> 16KB Guest (VS=16KB) two-stage walk + V=1 hit
    // ------------------------------------------------------------------------
    {
        // Guest physical layout (VS 16KB tables live at GPA 0x100000..0x10C000, data at GPA 0x200000)
        // Host physical layout (G 4KB tables map each 16KB guest chunk as 4KB pages, or 2MiB leaf)
        const uint64_t g_root  = 0x00100000ULL; // 16KB-aligned G-stage root (Sv39x4 4KB)
        const uint64_t g_l1    = 0x00110000ULL;
        const uint64_t g_l0_a  = 0x00111000ULL; // maps GPA 0x00200000..0x00210000 (4KB pages)
        const uint64_t vs_root_gpa = 0x00200000ULL;
        const uint64_t vs_l1_gpa   = 0x00204000ULL;
        const uint64_t vs_l0_gpa   = 0x00208000ULL;
        const uint64_t vs_root_hpa = 0x00300000ULL;
        const uint64_t vs_l1_hpa   = 0x00304000ULL;
        const uint64_t vs_l0_hpa   = 0x00308000ULL;

        const uint64_t target_va   = 0x0000000000041234ULL; // 16KB page 0x40000, offset 0x1234
        const uint64_t target_gpa  = 0x0020C000ULL;         // 16KB aligned GPA
        const uint64_t target_hpa0 = 0x00410000ULL;         // 4KB page for GPA +0x0000
        const uint64_t target_hpa1 = 0x00490000ULL;         // distinct 4KB page for GPA +0x1000!

        // Map VS-stage 16KB table GPAs -> HPAs in 4KB G-stage (map all 4x 4KB pages of each 16KB table)
        for (uint64_t off = 0; off < 0x4000ULL; off += 0x1000ULL) {
            h.map_sv39_4k(g_root, g_l1, g_l0_a, vs_root_gpa + off, vs_root_hpa + off, RWU_AD, true, 0);
            h.map_sv39_4k(g_root, g_l1, g_l0_a, vs_l1_gpa   + off, vs_l1_hpa   + off, RWU_AD, true, 0);
            h.map_sv39_4k(g_root, g_l1, g_l0_a, vs_l0_gpa   + off, vs_l0_hpa   + off, RWU_AD, true, 0);
        }
        // Map target_gpa + 0x0000 -> target_hpa0 and target_gpa + 0x1000 -> target_hpa1 (4KB G-stage!)
        h.map_sv39_4k(g_root, g_l1, g_l0_a, target_gpa + 0x0000ULL, target_hpa0, RWU_AD, true, 0);
        h.map_sv39_4k(g_root, g_l1, g_l0_a, target_gpa + 0x1000ULL, target_hpa1, RWU_AD, true, 0);

        // Write VS 16KB page table into HPA backing of vs_root_gpa / vs_l1_gpa / vs_l0_gpa
        uint64_t vs_vpn2 = (target_va >> 36) & 0x7ULL;
        uint64_t vs_vpn1 = (target_va >> 25) & 0x7FFULL;
        uint64_t vs_vpn0 = (target_va >> 14) & 0x7FFULL;
        h.ram.write64(vs_root_hpa + vs_vpn2 * 8, make_pte(vs_l1_gpa, PTE_V));
        h.ram.write64(vs_l1_hpa   + vs_vpn1 * 8, make_pte(vs_l0_gpa, PTE_V));
        h.ram.write64(vs_l0_hpa   + vs_vpn0 * 8, make_pte(target_gpa, RW_AD));

        XlReq req;
        req.va          = target_va; // offset 0x1234 -> lands in GPA + 0x1000 -> target_hpa1 + 0x234!
        req.kind        = 0;
        req.priv        = 1;
        req.v           = 1;
        req.vsatp_mode  = 8;
        req.vsatp_ppn   = vs_root_gpa >> 12;
        req.vsatp_asid  = 7;
        req.hgatp_mode  = 8;
        req.hgatp_ppn   = g_root >> 12;
        req.hgatp_vmid  = 3;
        req.pg16k_split = 1;
        req.hs_pg16k    = 0;
        req.vs_pg16k    = 1; // 16KB Guest
        req.g_pg16k     = 0; // 4KB Host

        auto r1 = h.translate(req);
        CHECK(r1.ok && !r1.fault && r1.pa == (target_hpa1 + 0x234ULL) && r1.pte_rds > 0,
              "1A: 4KB Host <-> 16KB Guest walk succeeded (pa=0x%llx exp=0x%llx rds=%llu)",
              (unsigned long long)r1.pa, (unsigned long long)(target_hpa1 + 0x234ULL),
              (unsigned long long)r1.pte_rds);

        // Repeat exact VA -> MUST HIT in V=1 TLB with 0 PTE reads!
        auto r2 = h.translate(req);
        CHECK(r2.ok && !r2.fault && r2.pa == (target_hpa1 + 0x234ULL) && r2.pte_rds == 0,
              "1A: V=1 4KB-Host/16KB-Guest 2nd access HIT TLB with 0 PTE reads (rds=%llu)",
              (unsigned long long)r2.pte_rds);

        // Adjacent 4KB sub-page inside the SAME 16KB VS page (offset 0x0234) MUST NOT alias to target_hpa1!
        req.va = 0x0000000000040234ULL;
        auto r3 = h.translate(req);
        CHECK(r3.ok && !r3.fault && r3.pa == (target_hpa0 + 0x234ULL) && r3.pte_rds > 0,
              "1A: 4KB Host sub-page inside 16KB Guest page maps distinctly to target_hpa0 (pa=0x%llx exp=0x%llx)",
              (unsigned long long)r3.pa, (unsigned long long)(target_hpa0 + 0x234ULL));
    }

    // ------------------------------------------------------------------------
    // 1B. Hybrid 16KB Host (G=16KB) <-> 4KB Guest (VS=4KB) two-stage walk + V=1 hit
    // ------------------------------------------------------------------------
    {
        const uint64_t g_root16   = 0x00500000ULL; // 16KB aligned
        const uint64_t g_l1_16    = 0x00504000ULL;
        const uint64_t g_l0_16    = 0x00508000ULL;
        const uint64_t vs4_r_gpa  = 0x00600000ULL; // all 3 4KB VS tables fit in one 16KB guest page!
        const uint64_t vs4_l1_gpa = 0x00601000ULL;
        const uint64_t vs4_l0_gpa = 0x00602000ULL;
        const uint64_t vs4_hpa    = 0x00700000ULL; // 16KB aligned HPA backing 0x00600000..0x00603FFF

        const uint64_t target_va  = 0x0000000000083456ULL; // 4KB page 0x83000
        const uint64_t target_gpa = 0x00608000ULL;         // inside 16KB guest page 0x00608000
        const uint64_t target_hpa = 0x00820000ULL;         // 16KB aligned HPA

        h.map_sv39_16k(g_root16, g_l1_16, g_l0_16, vs4_r_gpa,  vs4_hpa,    RWU_AD, true, 0);
        h.map_sv39_16k(g_root16, g_l1_16, g_l0_16, target_gpa, target_hpa, RWU_AD, true, 0);

        // Write 4KB VS page tables into vs4_hpa (+0x0000, +0x1000, +0x2000)
        uint64_t vpn2 = (target_va >> 30) & 0x1FFULL;
        uint64_t vpn1 = (target_va >> 21) & 0x1FFULL;
        uint64_t vpn0 = (target_va >> 12) & 0x1FFULL;
        h.ram.write64(vs4_hpa + 0x0000ULL + vpn2 * 8, make_pte(vs4_l1_gpa, PTE_V));
        h.ram.write64(vs4_hpa + 0x1000ULL + vpn1 * 8, make_pte(vs4_l0_gpa, PTE_V));
        h.ram.write64(vs4_hpa + 0x2000ULL + vpn0 * 8, make_pte(target_gpa, RW_AD));

        XlReq req;
        req.va          = target_va;
        req.priv        = 1;
        req.v           = 1;
        req.vsatp_mode  = 8;
        req.vsatp_ppn   = vs4_r_gpa >> 12;
        req.vsatp_asid  = 9;
        req.hgatp_mode  = 8;
        req.hgatp_ppn   = g_root16 >> 12;
        req.hgatp_vmid  = 4;
        req.pg16k_split = 1;
        req.vs_pg16k    = 0; // 4KB Guest
        req.g_pg16k     = 1; // 16KB Host

        auto r1 = h.translate(req);
        CHECK(r1.ok && !r1.fault && r1.pa == (target_hpa + 0x456ULL) && r1.pte_rds > 0,
              "1B: 16KB Host <-> 4KB Guest walk succeeded (pa=0x%llx exp=0x%llx)",
              (unsigned long long)r1.pa, (unsigned long long)(target_hpa + 0x456ULL));

        auto r2 = h.translate(req);
        CHECK(r2.ok && !r2.fault && r2.pa == (target_hpa + 0x456ULL) && r2.pte_rds == 0,
              "1B: V=1 16KB-Host/4KB-Guest 2nd access HIT TLB with 0 PTE reads (rds=%llu)",
              (unsigned long long)r2.pte_rds);
    }

    // ------------------------------------------------------------------------
    // 1C. Exact Combined Superpage Level min(vs_level, g_level)
    // ------------------------------------------------------------------------
    {
        // Case 1: VS = 2MiB superpage (lvl 1), G = 4KB leaf (lvl 0) -> min = 0 (NO alias!)
        const uint64_t g_root  = 0x01000000ULL;
        const uint64_t g_l1    = 0x01010000ULL;
        const uint64_t g_l0_t  = 0x01011000ULL; // maps VS table GPA 0x01200000
        const uint64_t g_l0_d  = 0x01012000ULL; // maps data GPAs 0x01400000 & 0x01401000
        const uint64_t vs_r_gpa  = 0x01200000ULL;
        const uint64_t vs_l1_gpa = 0x01201000ULL;
        const uint64_t vs_r_hpa  = 0x01300000ULL;
        const uint64_t vs_l1_hpa = 0x01301000ULL;
        const uint64_t data_gpa  = 0x01400000ULL; // 2MiB-aligned GPA
        const uint64_t hpa_p0    = 0x01510000ULL;
        const uint64_t hpa_p1    = 0x01599000ULL;

        h.map_sv39_4k(g_root, g_l1, g_l0_t, vs_r_gpa,  vs_r_hpa,  RWU_AD, true, 0);
        h.map_sv39_4k(g_root, g_l1, g_l0_t, vs_l1_gpa, vs_l1_hpa, RWU_AD, true, 0);
        h.map_sv39_4k(g_root, g_l1, g_l0_d, data_gpa + 0x0000ULL, hpa_p0, RWU_AD, true, 0);
        h.map_sv39_4k(g_root, g_l1, g_l0_d, data_gpa + 0x1000ULL, hpa_p1, RWU_AD, true, 0);

        // VS maps VA 0x00200000 (2MiB superpage, level=1) -> data_gpa (2MiB aligned!)
        const uint64_t va_base = 0x00200000ULL;
        h.ram.write64(vs_r_hpa  + ((va_base >> 30) & 0x1FFULL) * 8, make_pte(vs_l1_gpa, PTE_V));
        h.ram.write64(vs_l1_hpa + ((va_base >> 21) & 0x1FFULL) * 8, make_pte(data_gpa, RW_AD));

        XlReq req;
        req.va         = va_base + 0x0010ULL;
        req.priv       = 1;
        req.v          = 1;
        req.vsatp_mode = 8;
        req.vsatp_ppn  = vs_r_gpa >> 12;
        req.vsatp_asid = 1;
        req.hgatp_mode = 8;
        req.hgatp_ppn  = g_root >> 12;
        req.hgatp_vmid = 5;

        auto r0 = h.translate(req);
        CHECK(r0.ok && !r0.fault && r0.pa == (hpa_p0 + 0x10ULL),
              "1C: VS 2MiB / G 4KB page 0 translates to hpa_p0 (pa=0x%llx)", (unsigned long long)r0.pa);

        // Next 4KB page inside the SAME VS 2MiB superpage MUST NOT hit page 0's TLB entry!
        req.va = va_base + 0x1010ULL;
        auto r1 = h.translate(req);
        CHECK(r1.ok && !r1.fault && r1.pa == (hpa_p1 + 0x10ULL) && r1.pte_rds > 0,
              "1C: min(vs_level=1, g_level=0)=0 prevented 2MiB alias; page 1 resolved to hpa_p1 (pa=0x%llx)",
              (unsigned long long)r1.pa);

        // Case 2: VS = 2MiB (lvl 1) AND G = 2MiB (lvl 1) -> min = 1 (caches true 2MiB superpage!)
        const uint64_t gpa_2m = 0x01800000ULL;
        const uint64_t hpa_2m = 0x01C00000ULL;
        const uint64_t va_2m  = 0x00400000ULL;
        h.map_sv39_4k(g_root, g_l1, 0, gpa_2m, hpa_2m, RWU_AD, true, 1); // G-stage 2MiB leaf!
        h.ram.write64(vs_l1_hpa + ((va_2m >> 21) & 0x1FFULL) * 8, make_pte(gpa_2m, RW_AD));

        req.va = va_2m + 0x0020ULL;
        auto s0 = h.translate(req);
        CHECK(s0.ok && !s0.fault && s0.pa == (hpa_2m + 0x20ULL) && s0.pte_rds > 0,
              "1C: VS 2MiB / G 2MiB superpage walk succeeded");
        // Different 4KB offset (+0x5020) inside the SAME 2MiB superpage MUST HIT with 0 PTE reads!
        req.va = va_2m + 0x5020ULL;
        auto s1 = h.translate(req);
        CHECK(s1.ok && !s1.fault && s1.pa == (hpa_2m + 0x5020ULL) && s1.pte_rds == 0,
              "1C: min(vs_level=1, g_level=1)=1 cached full 2MiB superpage (0 PTE reads on +0x5020!)");
    }

    // ------------------------------------------------------------------------
    // 1D. 64-Entry Capacity (16 sets x 4 ways), Eviction, VMID/ASID/TID & HFENCE
    // ------------------------------------------------------------------------
    {
        h.reset();
        h.ram.mem.clear();
        // Use V=1 with vsatp=Bare + hgatp=Sv39x4 (4KB) for clean 64-entry fill across sets 0..15, ways 0..3
        const uint64_t g_root = 0x02000000ULL;
        const uint64_t g_l1   = 0x02010000ULL;
        const uint64_t g_l0   = 0x02020000ULL;

        for (int i = 0; i < 65; ++i) {
            uint64_t va  = 0x00100000ULL + uint64_t(i) * 0x1000ULL;
            uint64_t hpa = 0x03000000ULL + uint64_t(i) * 0x1000ULL;
            h.map_sv39_4k(g_root, g_l1, g_l0, va, hpa, RWU_AD, true, 0);
        }

        XlReq req;
        req.priv       = 1;
        req.v          = 1;
        req.vsatp_mode = 0; // Bare VS
        req.hgatp_mode = 8; // Sv39x4 G
        req.hgatp_ppn  = g_root >> 12;
        req.hgatp_vmid = 10;

        // Fill all 64 entries (16 sets x 4 ways)
        bool all_fill_ok = true;
        for (int i = 0; i < 64; ++i) {
            req.va = 0x00100000ULL + uint64_t(i) * 0x1000ULL + 0x80ULL;
            auto r = h.translate(req);
            if (!r.ok || r.fault || r.pa != (0x03000000ULL + uint64_t(i) * 0x1000ULL + 0x80ULL)) {
                all_fill_ok = false;
            }
        }
        CHECK(all_fill_ok && h.dut.o_evict_ctr == 0,
              "1D: 64 distinct V=1 entries filled with 0 evictions (evicts=%u)", h.dut.o_evict_ctr);

        // Re-read ALL 64 entries -> EVERY SINGLE ONE MUST HIT with 0 PTE reads!
        int hits64 = 0;
        for (int i = 0; i < 64; ++i) {
            req.va = 0x00100000ULL + uint64_t(i) * 0x1000ULL + 0x80ULL;
            auto r = h.translate(req);
            if (r.ok && !r.fault && r.pte_rds == 0 &&
                r.pa == (0x03000000ULL + uint64_t(i) * 0x1000ULL + 0x80ULL)) {
                hits64++;
            }
        }
        CHECK(hits64 == 64, "1D: All 64/64 entries HIT in 16x4 TLB with 0 PTE reads (got %d/64)", hits64);

        // 65th entry maps into set 0 -> triggers exactly 1 eviction!
        req.va = 0x00100000ULL + 64ULL * 0x1000ULL + 0x80ULL;
        auto r65 = h.translate(req);
        CHECK(r65.ok && !r65.fault && h.dut.o_evict_ctr == 1,
              "1D: 65th entry triggers exactly 1 eviction (evicts=%u)", h.dut.o_evict_ctr);

        // Now test VMID isolation, HFENCE.VVMA (with G-preserve), HFENCE.GVMA, and V=0 isolation!
        h.reset();
        h.ram.mem.clear();
        const uint64_t hs_root = 0x04000000ULL, hs_l1 = 0x04001000ULL, hs_l0 = 0x04002000ULL;
        const uint64_t vm1_gr  = 0x04100000ULL, vm1_gl1 = 0x04110000ULL, vm1_gl0 = 0x04111000ULL;
        const uint64_t vm2_gr  = 0x04200000ULL, vm2_gl1 = 0x04210000ULL, vm2_gl0 = 0x04211000ULL;
        const uint64_t vs_r    = 0x04300000ULL, vs_l1 = 0x04301000ULL, vs_l0 = 0x04302000ULL;
        const uint64_t va_ng   = 0x00010000ULL; // non-global guest VA
        const uint64_t va_gl   = 0x00011000ULL; // global guest VA (PTE.G=1)
        const uint64_t va_host = 0x00010000ULL; // same VA in host V=0!

        // Host V=0 mapping
        h.map_sv39_4k(hs_root, hs_l1, hs_l0, va_host, 0x05000000ULL, RW_AD, false, 0);
        // VS page table (identity-mapped GPA in both VMIDs for simplicity)
        for (uint64_t p : {vs_r, vs_l1, vs_l0}) {
            h.map_sv39_4k(vm1_gr, vm1_gl1, vm1_gl0, p, p, RWU_AD, true, 0);
            h.map_sv39_4k(vm2_gr, vm2_gl1, vm2_gl0, p, p, RWU_AD, true, 0);
        }
        // VS maps va_ng -> GPA 0x04400000 (G=0) and va_gl -> GPA 0x04401000 (G=1)
        h.map_sv39_4k(vs_r, vs_l1, vs_l0, va_ng, 0x04400000ULL, RW_AD, false, 0);
        h.map_sv39_4k(vs_r, vs_l1, vs_l0, va_gl, 0x04401000ULL, RW_AD | PTE_G, false, 0);
        // VMID 1 maps GPAs -> 0x06100000 / 0x06101000; VMID 2 maps GPAs -> 0x06200000 / 0x06201000
        h.map_sv39_4k(vm1_gr, vm1_gl1, vm1_gl0, 0x04400000ULL, 0x06100000ULL, RWU_AD, true, 0);
        h.map_sv39_4k(vm1_gr, vm1_gl1, vm1_gl0, 0x04401000ULL, 0x06101000ULL, RWU_AD, true, 0);
        h.map_sv39_4k(vm2_gr, vm2_gl1, vm2_gl0, 0x04400000ULL, 0x06200000ULL, RWU_AD, true, 0);
        h.map_sv39_4k(vm2_gr, vm2_gl1, vm2_gl0, 0x04401000ULL, 0x06201000ULL, RWU_AD, true, 0);

        XlReq r_host;
        r_host.va = va_host; r_host.v = 0; r_host.satp_mode = 8; r_host.satp_ppn = hs_root >> 12; r_host.satp_asid = 1;
        XlReq r_vm1_ng;
        r_vm1_ng.va = va_ng; r_vm1_ng.v = 1; r_vm1_ng.vsatp_mode = 8; r_vm1_ng.vsatp_ppn = vs_r >> 12;
        r_vm1_ng.vsatp_asid = 10; r_vm1_ng.hgatp_mode = 8; r_vm1_ng.hgatp_ppn = vm1_gr >> 12; r_vm1_ng.hgatp_vmid = 1;
        XlReq r_vm1_gl = r_vm1_ng; r_vm1_gl.va = va_gl;
        XlReq r_vm2_ng = r_vm1_ng; r_vm2_ng.hgatp_ppn = vm2_gr >> 12; r_vm2_ng.hgatp_vmid = 2;
        XlReq r_vm2_gl = r_vm2_ng; r_vm2_gl.va = va_gl;

        // Populate all 5 entries
        CHECK(h.translate(r_host).pa   == 0x05000000ULL, "1D: Host V=0 entry installed");
        CHECK(h.translate(r_vm1_ng).pa == 0x06100000ULL, "1D: VMID=1 non-global installed");
        CHECK(h.translate(r_vm1_gl).pa == 0x06101000ULL, "1D: VMID=1 global installed");
        CHECK(h.translate(r_vm2_ng).pa == 0x06200000ULL, "1D: VMID=2 non-global installed (distinct from VMID=1!)");
        CHECK(h.translate(r_vm2_gl).pa == 0x06201000ULL, "1D: VMID=2 global installed");

        // All 5 coexist and hit with 0 PTE reads!
        CHECK(h.translate(r_host).pte_rds   == 0 &&
              h.translate(r_vm1_ng).pte_rds == 0 &&
              h.translate(r_vm1_gl).pte_rds == 0 &&
              h.translate(r_vm2_ng).pte_rds == 0 &&
              h.translate(r_vm2_gl).pte_rds == 0,
              "1D: Host V=0 + VMID=1 + VMID=2 all coexist with 0-PTE-read hits");

        // HFENCE.VVMA(vmid=1, asid=10, all VA): flushes ONLY vm1_ng; preserves vm1_gl, vm2_*, and host V=0!
        h.pulse_hfence_vvma(1, true, 10, false, 0);
        CHECK(h.translate(r_host).pte_rds   == 0, "1D: HFENCE.VVMA preserved host V=0 entry");
        CHECK(h.translate(r_vm1_gl).pte_rds == 0, "1D: HFENCE.VVMA(asid!=0) preserved VMID=1 global entry");
        CHECK(h.translate(r_vm2_ng).pte_rds == 0, "1D: HFENCE.VVMA(vmid=1) preserved VMID=2 entry");
        CHECK(h.translate(r_vm1_ng).pte_rds >  0, "1D: HFENCE.VVMA(vmid=1,asid=10) invalidated VMID=1 non-global");

        // HFENCE.VVMA(vmid=1, all ASID, all VA): flushes vm1_gl too; still preserves vm2_* and host V=0!
        h.pulse_hfence_vvma(1, false, 0, false, 0);
        CHECK(h.translate(r_host).pte_rds   == 0, "1D: HFENCE.VVMA(all ASID) preserved host V=0");
        CHECK(h.translate(r_vm2_ng).pte_rds == 0, "1D: HFENCE.VVMA(vmid=1,all) preserved VMID=2");
        CHECK(h.translate(r_vm1_gl).pte_rds >  0, "1D: HFENCE.VVMA(vmid=1,all) invalidated VMID=1 global");

        // HFENCE.GVMA(vmid=2, gpa=0x04400000): flushes ONLY vm2_ng; preserves vm2_gl and host V=0!
        h.pulse_hfence_gvma(true, 2, true, 0x04400000ULL);
        CHECK(h.translate(r_host).pte_rds   == 0, "1D: HFENCE.GVMA preserved host V=0");
        CHECK(h.translate(r_vm2_gl).pte_rds == 0, "1D: HFENCE.GVMA(specific GPA) preserved other GPA in VMID=2");
        CHECK(h.translate(r_vm2_ng).pte_rds >  0, "1D: HFENCE.GVMA(specific GPA) invalidated matching GPA in VMID=2");

        // HFENCE.GVMA(all VMID, all GPA): flushes all V=1 while STILL preserving host V=0!
        h.pulse_hfence_gvma(false, 0, false, 0);
        CHECK(h.translate(r_host).pte_rds   == 0, "1D: HFENCE.GVMA(all) preserved host V=0");
        CHECK(h.translate(r_vm2_gl).pte_rds >  0, "1D: HFENCE.GVMA(all) invalidated VMID=2 entry");

        // SMT TID isolation & targeted TID flush
        XlReq r_t0 = r_host; r_t0.tid_tag_en = 1; r_t0.tid = 0; r_t0.va = 0x00012000ULL;
        h.map_sv39_4k(hs_root, hs_l1, hs_l0, 0x00012000ULL, 0x05002000ULL, RW_AD, false, 0);
        XlReq r_t1 = r_t0; r_t1.tid = 1;
        CHECK(h.translate(r_t0).pte_rds > 0, "1D: SMT TID=0 entry installed");
        CHECK(h.translate(r_t1).pte_rds > 0, "1D: SMT TID=1 entry missed TID=0 and installed separately");
        CHECK(h.translate(r_t0).pte_rds == 0 && h.translate(r_t1).pte_rds == 0,
              "1D: SMT TID=0 and TID=1 coexist with 0-PTE-read hits");
        h.pulse_tid_flush(0);
        CHECK(h.translate(r_t1).pte_rds == 0, "1D: TID flush(0) preserved TID=1 entry");
        CHECK(h.translate(r_t0).pte_rds >  0, "1D: TID flush(0) invalidated TID=0 entry");
    }

    // ------------------------------------------------------------------------
    // 1E. Svadu (adue_en_i=1) vs Svade (adue_en_i=0) AND Svvptc (svvptc_en_i=1)
    // ------------------------------------------------------------------------
    {
        h.reset();
        h.ram.mem.clear();
        const uint64_t root = 0x08000000ULL, l1 = 0x08001000ULL, l0 = 0x08002000ULL;
        const uint64_t va_ad  = 0x00020000ULL;
        const uint64_t va_inv = 0x00021000ULL;
        const uint64_t pte_ad_pa  = l0 + ((va_ad  >> 12) & 0x1FFULL) * 8;
        const uint64_t pte_inv_pa = l0 + ((va_inv >> 12) & 0x1FFULL) * 8;

        // Valid leaf with A=0, D=0
        h.map_sv39_4k(root, l1, l0, va_ad, 0x09000000ULL, PTE_V | PTE_R | PTE_W, false, 0);
        // Invalid V=0 PTE
        h.map_sv39_4k(root, l1, l0, va_inv, 0x09001000ULL, 0ULL, false, 0);

        XlReq req;
        req.va = va_ad; req.kind = 0; req.priv = 1; req.v = 0;
        req.satp_mode = 8; req.satp_ppn = root >> 12; req.satp_asid = 1;
        req.adue_en = 0; req.svvptc_en = 1;

        // Svade (adue=0): load faults with cause 13, 0 PTE writes, RAM PTE untouched!
        auto r_svade = h.translate(req);
        CHECK(r_svade.ok && r_svade.fault && r_svade.cause == 13 &&
              r_svade.pte_wrs == 0 && (h.ram.read64(pte_ad_pa) & (PTE_A | PTE_D)) == 0,
              "1E: Svade (adue=0) faults on A=0 with 0 PTE writes (cause=%u)", r_svade.cause);

        // Svadu (adue=1): load atomically sets A=1 in RAM and succeeds!
        req.adue_en = 1;
        auto r_svadu_ld = h.translate(req);
        CHECK(r_svadu_ld.ok && !r_svadu_ld.fault && r_svadu_ld.pa == 0x09000000ULL &&
              r_svadu_ld.pte_wrs == 1 && (h.ram.read64(pte_ad_pa) & (PTE_A | PTE_D)) == PTE_A,
              "1E: Svadu (adue=1) load atomically set A=1 in RAM (wrs=%llu pte=0x%llx)",
              (unsigned long long)r_svadu_ld.pte_wrs, (unsigned long long)h.ram.read64(pte_ad_pa));

        // Svadu (adue=1): store to same page misses (cached D=0), atomically sets D=1 in RAM, succeeds!
        req.kind = 1;
        auto r_svadu_st = h.translate(req);
        CHECK(r_svadu_st.ok && !r_svadu_st.fault && r_svadu_st.pa == 0x09000000ULL &&
              r_svadu_st.pte_wrs == 1 && (h.ram.read64(pte_ad_pa) & (PTE_A | PTE_D)) == (PTE_A | PTE_D),
              "1E: Svadu (adue=1) store atomically set D=1 in RAM (wrs=%llu pte=0x%llx)",
              (unsigned long long)r_svadu_st.pte_wrs, (unsigned long long)h.ram.read64(pte_ad_pa));

        // Svvptc: invalid V=0 PTE faults without installing; updating V=0->V=1 succeeds WITHOUT SFENCE!
        req.va = va_inv; req.kind = 0;
        uint32_t inst_before = h.dut.o_install_ctr;
        auto r_inv = h.translate(req);
        CHECK(r_inv.ok && r_inv.fault && r_inv.cause == 13 && h.dut.o_install_ctr == inst_before,
              "1E: Svvptc faults on V=0 without caching negative PTE");
        h.ram.write64(pte_inv_pa, make_pte(0x09001000ULL, PTE_V | PTE_R | PTE_A));
        auto r_now_valid = h.translate(req);
        CHECK(r_now_valid.ok && !r_now_valid.fault && r_now_valid.pa == 0x09001000ULL,
              "1E: Svvptc V=0->V=1 transition succeeds immediately without SFENCE.VMA");
    }
}

} // namespace suite_mmu

// ============================================================================
// Suite 2: Full Ratified Smepmp (MML / MMWP / RLB) Truth Table
// ============================================================================
namespace suite_smepmp {

static constexpr uint16_t CSR_PMPCFG0  = 0x3A0;
static constexpr uint16_t CSR_PMPADDR0 = 0x3B0;

static void step(Vmosaic_pmp& dut) {
    dut.clk_i = 0; dut.eval();
    dut.clk_i = 1; dut.eval();
}

static void write_csr(Vmosaic_pmp& dut, uint16_t addr, uint64_t val, uint8_t mseccfg) {
    dut.mseccfg_i   = mseccfg;
    dut.csr_addr_i  = addr;
    dut.csr_wdata_i = val;
    dut.csr_we_i    = 1;
    step(dut);
    dut.csr_we_i    = 0;
    dut.eval();
}

static bool query(Vmosaic_pmp& dut, uint64_t addr, uint8_t priv,
                  bool r, bool w, bool x, uint8_t mseccfg, bool* matched = nullptr) {
    dut.mseccfg_i   = mseccfg;
    dut.req_addr_i  = addr;
    dut.req_bytes_i = 4;
    dut.req_priv_i  = priv;
    dut.req_r_i     = r ? 1 : 0;
    dut.req_w_i     = w ? 1 : 0;
    dut.req_x_i     = x ? 1 : 0;
    dut.eval();
    if (matched) *matched = (dut.matched_o != 0);
    return dut.allow_o != 0;
}

static void run() {
    std::printf("--- Suite 2: Full Ratified Smepmp (MML / MMWP / RLB) ---\n");
    Vmosaic_pmp dut;
    dut.shared_mode_i = 0;
    dut.pg16k_en_i    = 0;
    dut.fill_sup_lvl_i= 0;
    dut.csr_we_i      = 0;
    dut.mseccfg_i     = 0;
    dut.rst_i         = 1;
    for (int i = 0; i < 3; ++i) step(dut);
    dut.rst_i = 0;
    step(dut);

    // Expected ratified Smepmp Table 2 for {L, R, W, X} = 0..15:
    // Each row: {M_R, M_W, M_X, SU_R, SU_W, SU_X}
    static const bool kTable[16][6] = {
        {0,0,0, 0,0,0}, // 0000: Inaccessible
        {0,0,0, 0,0,1}, // 0001: S/U X
        {1,1,0, 1,0,0}, // 0010: Shared data: M RW, S/U RO
        {1,1,0, 1,1,0}, // 0011: Shared data: M RW, S/U RW
        {0,0,0, 1,0,0}, // 0100: S/U R
        {0,0,0, 1,0,1}, // 0101: S/U RX
        {0,0,0, 1,1,0}, // 0110: S/U RW
        {0,0,0, 1,1,1}, // 0111: S/U RWX
        {0,0,0, 0,0,0}, // 1000: Locked Inaccessible
        {0,0,1, 0,0,0}, // 1001: Locked M X
        {0,0,1, 0,0,1}, // 1010: Locked Shared Code: M/SU X
        {1,0,1, 0,0,1}, // 1011: Locked Shared Code: M RX, SU X
        {1,0,0, 0,0,0}, // 1100: Locked M R
        {1,0,1, 0,0,0}, // 1101: Locked M RX
        {1,1,0, 0,0,0}, // 1110: Locked M RW
        {1,0,0, 1,0,0}, // 1111: Locked Shared Data: M/SU RO
    };

    // Program PMP entry 0 as 4KB NAPOT covering [0x10000, 0x11000): pmpaddr0 = (0x10000>>2) | 0x1FF
    write_csr(dut, CSR_PMPADDR0, (0x10000ULL >> 2) | 0x1FFULL, 0x5 /*MML=1,RLB=1*/);

    int row_ok = 0;
    for (int row = 0; row < 16; ++row) {
        uint8_t l = (row >> 3) & 1;
        uint8_t r = (row >> 2) & 1;
        uint8_t w = (row >> 1) & 1;
        uint8_t x = (row >> 0) & 1;
        uint8_t cfg = uint8_t((l << 7) | (3 << 3) | (x << 2) | (w << 1) | r);
        // Write with RLB=1, MML=1 so we can install and overwrite every locked/M-exec row!
        write_csr(dut, CSR_PMPCFG0, cfg, 0x5 /*RLB|MML*/);

        bool m_match = false, s_match = false;
        bool mr = query(dut, 0x10080ULL, 3, 1,0,0, 0x1 /*MML=1*/, &m_match);
        bool mw = query(dut, 0x10080ULL, 3, 0,1,0, 0x1);
        bool mx = query(dut, 0x10080ULL, 3, 0,0,1, 0x1);
        bool sr = query(dut, 0x10080ULL, 1, 1,0,0, 0x1, &s_match);
        bool sw = query(dut, 0x10080ULL, 1, 0,1,0, 0x1);
        bool sx = query(dut, 0x10080ULL, 1, 0,0,1, 0x1);

        bool exact = m_match && s_match &&
                     (mr == kTable[row][0]) && (mw == kTable[row][1]) && (mx == kTable[row][2]) &&
                     (sr == kTable[row][3]) && (sw == kTable[row][4]) && (sx == kTable[row][5]);
        if (exact) row_ok++;
        else std::fprintf(stderr, "  Smepmp row %x mismatch: got M=%d%d%d S=%d%d%d\n",
                          row, mr, mw, mx, sr, sw, sx);
    }
    CHECK(row_ok == 16, "2A: All 16/16 Smepmp Table 2 rows (96 priv/RWX checks) matched exactly (%d/16)", row_ok);

    // Unmatched address 0x80000: test MMWP=1 (fail-closed) vs MML=1/MMWP=0 (M RW ok, X denied)
    bool um_m = true;
    CHECK(!query(dut, 0x80000ULL, 3, 1,0,0, 0x2 /*MMWP*/, &um_m) && !um_m &&
          !query(dut, 0x80000ULL, 3, 0,1,0, 0x2) &&
          !query(dut, 0x80000ULL, 3, 0,0,1, 0x2),
          "2B: MMWP=1 denies unmatched M-mode R/W/X (fail-closed)");

    CHECK( query(dut, 0x80000ULL, 3, 1,0,0, 0x1 /*MML only*/) &&
           query(dut, 0x80000ULL, 3, 0,1,0, 0x1) &&
          !query(dut, 0x80000ULL, 3, 0,0,1, 0x1),
          "2C: MML=1,MMWP=0 allows unmatched M R/W but denies unmatched M X");

    // Reset and verify MML=1, RLB=0 blocks new M-exec rule writes (4'b1001, 1010, 1011, 1101)
    dut.rst_i = 1; step(dut); dut.rst_i = 0; step(dut);
    write_csr(dut, CSR_PMPADDR0, (0x20000ULL >> 2) | 0x1FFULL, 0x1);
    const uint8_t m_exec_cfgs[4] = {0x9C /*1001*/, 0x9A /*1010*/, 0x9E /*1011*/, 0x9D /*1101*/};
    bool all_blocked = true;
    for (uint8_t c : m_exec_cfgs) {
        write_csr(dut, CSR_PMPCFG0, c, 0x1 /*MML=1, RLB=0*/);
        dut.csr_addr_i = CSR_PMPCFG0;
        dut.eval();
        if ((dut.csr_rdata_o & 0xFFULL) != 0ULL) all_blocked = false;
    }
    CHECK(all_blocked, "2D: MML=1,RLB=0 rejected all 4 new M-mode executable rule encodings");

    // Non-M-exec locked rule (4'b1110 = M RW: L=1,A=3,X=0,W=1,R=1 -> 0x9B) IS allowed, then locked under RLB=0!
    write_csr(dut, CSR_PMPCFG0, 0x9B, 0x1);
    dut.csr_addr_i = CSR_PMPCFG0; dut.eval();
    uint8_t after_lock = uint8_t(dut.csr_rdata_o & 0xFFULL);
    write_csr(dut, CSR_PMPCFG0, 0x00, 0x1 /*RLB=0*/);
    dut.csr_addr_i = CSR_PMPCFG0; dut.eval();
    uint8_t after_rlb0 = uint8_t(dut.csr_rdata_o & 0xFFULL);
    write_csr(dut, CSR_PMPCFG0, 0x1D /*S/U RX*/, 0x5 /*RLB=1*/);
    dut.csr_addr_i = CSR_PMPCFG0; dut.eval();
    uint8_t after_rlb1 = uint8_t(dut.csr_rdata_o & 0xFFULL);
    CHECK(after_lock == 0x9B && after_rlb0 == 0x9B && after_rlb1 == 0x1D,
          "2E: Locked M-RW installed, immutable under RLB=0, writable under RLB=1 (0x%02x/0x%02x/0x%02x)",
          after_lock, after_rlb0, after_rlb1);

    // Legacy compatibility (mseccfg=0): R=0,W=1 canonicalizes to R=1,W=1; unlocked allows M
    dut.rst_i = 1; step(dut); dut.rst_i = 0; step(dut);
    write_csr(dut, CSR_PMPADDR0, (0x30000ULL >> 2) | 0x1FFULL, 0x0);
    write_csr(dut, CSR_PMPCFG0, 0x1A /*L=0,A=NAPOT,X=0,W=1,R=0*/, 0x0);
    dut.csr_addr_i = CSR_PMPCFG0; dut.eval();
    CHECK((dut.csr_rdata_o & 0xFFULL) == 0x1B &&
          query(dut, 0x30010ULL, 3, 0,0,1, 0x0),
          "2F: Legacy mseccfg=0 preserves R=0,W=1->R=1,W=1 WARL and unlocked M allow");
}

} // namespace suite_smepmp

// ============================================================================
// Suite 3: Official NIST FIPS-197 / SP 800-38D / FIPS-180-4 / SM4 Crypto Tests
// ============================================================================
namespace suite_crypto {

[[maybe_unused]] static constexpr uint8_t OP_VCLMUL  = 0;
[[maybe_unused]] static constexpr uint8_t OP_VCLMULH = 1;
static constexpr uint8_t OP_VGHSH   = 2;
static constexpr uint8_t OP_VAESEF  = 3;
static constexpr uint8_t OP_VAESDF  = 4;
static constexpr uint8_t OP_VAESKF1 = 5;
static constexpr uint8_t OP_VSHA2CH = 6;
static constexpr uint8_t OP_VSHA2MS = 7;
static constexpr uint8_t OP_VSM4R   = 8;
[[maybe_unused]] static constexpr uint8_t OP_VSM3C   = 9;
static constexpr uint8_t OP_VAESEM  = 10;
static constexpr uint8_t OP_VAESDM  = 11;
static constexpr uint8_t OP_VAESKF2 = 12;
static constexpr uint8_t OP_VGMUL   = 13;
static constexpr uint8_t OP_VSHA2CL = 14;
static constexpr uint8_t OP_VAESZ   = 15;

using U128 = std::array<uint32_t, 4>; // word[0]=bits[31:0], word[3]=bits[127:96]

static U128 bytes_to_u128(const uint8_t b[16]) {
    U128 w = {0, 0, 0, 0};
    for (int i = 0; i < 4; ++i) {
        w[i] = uint32_t(b[i*4 + 0]) |
               (uint32_t(b[i*4 + 1]) << 8) |
               (uint32_t(b[i*4 + 2]) << 16) |
               (uint32_t(b[i*4 + 3]) << 24);
    }
    return w;
}

static U128 hex_to_u128(const char* hex) {
    uint8_t b[16] = {0};
    for (int i = 0; i < 16; ++i) {
        unsigned v = 0;
        std::sscanf(hex + i * 2, "%2x", &v);
        b[i] = uint8_t(v);
    }
    return bytes_to_u128(b);
}

static std::string u128_to_hex(const U128& w) {
    char buf[33];
    for (int i = 0; i < 4; ++i) {
        std::snprintf(buf + i * 8, 9, "%02x%02x%02x%02x",
                      (w[i] >> 0) & 0xFF, (w[i] >> 8) & 0xFF,
                      (w[i] >> 16) & 0xFF, (w[i] >> 24) & 0xFF);
    }
    return std::string(buf);
}

struct CryptoRunner {
    Vmosaic_vec_crypto dut;

    void step() {
        dut.clk = 0; dut.eval();
        dut.clk = 1; dut.eval();
    }

    void reset() {
        dut.rst_n = 0;
        dut.req_valid_i = 0;
        dut.op_sel_i = 0;
        dut.vsew_i = 2;
        dut.vl_i = 4;
        dut.vstart_i = 0;
        dut.rcon_imm_i = 1;
        for (int i = 0; i < 4; ++i) {
            dut.vs1_data_i[i] = 0; dut.vs2_data_i[i] = 0; dut.vd_old_data_i[i] = 0;
            dut.vs1_hi_data_i[i] = 0; dut.vs2_hi_data_i[i] = 0; dut.vd_old_hi_data_i[i] = 0;
        }
        for (int i = 0; i < 4; ++i) step();
        dut.rst_n = 1;
        step();
    }

    U128 exec(uint8_t op, uint8_t sew, const U128& vd, const U128& vs2,
              const U128& vs1 = {0,0,0,0}, uint8_t rcon = 1,
              U128* hi_out = nullptr,
              const U128& vd_hi = {0,0,0,0}, const U128& vs2_hi = {0,0,0,0},
              const U128& vs1_hi = {0,0,0,0}, int* lat_out = nullptr, bool* ill_out = nullptr) {
        dut.req_valid_i = 1;
        dut.op_sel_i    = op;
        dut.vsew_i      = sew;
        dut.vl_i        = (sew == 3) ? 2 : 4;
        dut.vstart_i    = 0;
        dut.rcon_imm_i  = rcon;
        for (int i = 0; i < 4; ++i) {
            dut.vd_old_data_i[i]    = vd[i];
            dut.vs2_data_i[i]       = vs2[i];
            dut.vs1_data_i[i]       = vs1[i];
            dut.vd_old_hi_data_i[i] = vd_hi[i];
            dut.vs2_hi_data_i[i]    = vs2_hi[i];
            dut.vs1_hi_data_i[i]    = vs1_hi[i];
        }
        step();
        dut.req_valid_i = 0;
        int lat = 1;
        while (!dut.resp_valid_o && lat < 10) {
            step();
            lat++;
        }
        if (lat_out) *lat_out = lat;
        if (ill_out) *ill_out = (dut.resp_illegal_o != 0);
        U128 out;
        for (int i = 0; i < 4; ++i) out[i] = dut.resp_data_o[i];
        if (hi_out) {
            for (int i = 0; i < 4; ++i) (*hi_out)[i] = dut.resp_hi_data_o[i];
        }
        return out;
    }
};

static void run() {
    std::printf("--- Suite 3: NIST FIPS-197 AES / SP 800-38D GCM / FIPS-180-4 SHA-2 / SM4 ---\n");
    CryptoRunner c;
    c.reset();

    // ------------------------------------------------------------------------
    // 3A. Official NIST FIPS-197 Appendix C.1 AES-128 Key Schedule + Enc + Dec
    // ------------------------------------------------------------------------
    {
        U128 rk[11];
        rk[0] = hex_to_u128("000102030405060708090a0b0c0d0e0f");
        for (int r = 1; r <= 10; ++r) {
            rk[r] = c.exec(OP_VAESKF1, 2, {0,0,0,0}, rk[r-1], {0,0,0,0}, uint8_t(r));
        }
        CHECK(u128_to_hex(rk[10]) == "13111d7fe3944a17f307a78b4d2b30c5",
              "3A: FIPS-197 AES-128 RK[10] exact (%s)", u128_to_hex(rk[10]).c_str());

        U128 pt = hex_to_u128("00112233445566778899aabbccddeeff");
        U128 st = c.exec(OP_VAESZ, 2, pt, rk[0]);
        for (int r = 1; r <= 9; ++r) st = c.exec(OP_VAESEM, 2, st, rk[r]);
        U128 ct = c.exec(OP_VAESEF, 2, st, rk[10]);
        CHECK(u128_to_hex(ct) == "69c4e0d86a7b0430d8cdb78070b4c55a",
              "3A: FIPS-197 Appendix C.1 AES-128 Encrypt exact (%s)", u128_to_hex(ct).c_str());

        // Full hardware AES-128 Decrypt back to PT
        U128 dst = c.exec(OP_VAESZ, 2, ct, rk[10]);
        for (int r = 9; r >= 1; --r) dst = c.exec(OP_VAESDM, 2, dst, rk[r]);
        U128 rec = c.exec(OP_VAESDF, 2, dst, rk[0]);
        CHECK(u128_to_hex(rec) == "00112233445566778899aabbccddeeff",
              "3A: FIPS-197 Appendix C.1 AES-128 Decrypt bit-exact (%s)", u128_to_hex(rec).c_str());
    }

    // ------------------------------------------------------------------------
    // 3B. Official NIST FIPS-197 Appendix C.3 AES-256 Key Schedule + Enc + Dec
    // ------------------------------------------------------------------------
    {
        U128 rk[15];
        rk[0] = hex_to_u128("000102030405060708090a0b0c0d0e0f");
        rk[1] = hex_to_u128("101112131415161718191a1b1c1d1e1f");
        for (int r = 2; r <= 14; ++r) {
            rk[r] = c.exec(OP_VAESKF2, 2, rk[r-2], rk[r-1], {0,0,0,0}, uint8_t(r));
        }
        U128 pt = hex_to_u128("00112233445566778899aabbccddeeff");
        U128 st = c.exec(OP_VAESZ, 2, pt, rk[0]);
        for (int r = 1; r <= 13; ++r) st = c.exec(OP_VAESEM, 2, st, rk[r]);
        U128 ct = c.exec(OP_VAESEF, 2, st, rk[14]);
        CHECK(u128_to_hex(ct) == "8ea2b7ca516745bfeafc49904b496089",
              "3B: FIPS-197 Appendix C.3 AES-256 Encrypt exact (%s)", u128_to_hex(ct).c_str());

        U128 dst = c.exec(OP_VAESZ, 2, ct, rk[14]);
        for (int r = 13; r >= 1; --r) dst = c.exec(OP_VAESDM, 2, dst, rk[r]);
        U128 rec = c.exec(OP_VAESDF, 2, dst, rk[0]);
        CHECK(u128_to_hex(rec) == "00112233445566778899aabbccddeeff",
              "3B: FIPS-197 Appendix C.3 AES-256 Decrypt bit-exact (%s)", u128_to_hex(rec).c_str());
    }

    // ------------------------------------------------------------------------
    // 3C. Official NIST SP 800-38D AES-GCM Test Case 2 (Zvkg vghsh.vv / vgmul.vv)
    // ------------------------------------------------------------------------
    {
        // Derive H = AES_0(0^128) directly with hardware AES-128!
        U128 rk0[11];
        rk0[0] = hex_to_u128("00000000000000000000000000000000");
        for (int r = 1; r <= 10; ++r) rk0[r] = c.exec(OP_VAESKF1, 2, {0,0,0,0}, rk0[r-1], {0,0,0,0}, uint8_t(r));
        U128 H = c.exec(OP_VAESZ, 2, rk0[0], rk0[0]);
        for (int r = 1; r <= 9; ++r) H = c.exec(OP_VAESEM, 2, H, rk0[r]);
        H = c.exec(OP_VAESEF, 2, H, rk0[10]);
        CHECK(u128_to_hex(H) == "66e94bd4ef8a2c3b884cfa59ca342b2e",
              "3C: SP 800-38D H = AES_0(0) exact (%s)", u128_to_hex(H).c_str());

        U128 C   = hex_to_u128("0388dace60b6a392f328c2b971b2fe78");
        U128 len = hex_to_u128("00000000000000000000000000000080");
        U128 x1_gmul  = c.exec(OP_VGMUL, 2, C, H);
        U128 x1_ghash = c.exec(OP_VGHSH, 2, {0,0,0,0}, H, C);
        U128 x2       = c.exec(OP_VGHSH, 2, x1_ghash, H, len);
        CHECK(u128_to_hex(x1_gmul) == "5e2ec746917062882c85b0685353deb7" &&
              x1_gmul == x1_ghash,
              "3C: SP 800-38D vgmul.vv & vghsh.vv X1 exact (%s)", u128_to_hex(x1_gmul).c_str());
        CHECK(u128_to_hex(x2) == "f38cbb1ad69223dcc3457ae5b6b0f885",
              "3C: SP 800-38D GCM Test Case 2 GHASH X2 exact (%s)", u128_to_hex(x2).c_str());
    }

    // ------------------------------------------------------------------------
    // 3D. Official NIST FIPS-180-4 SHA-256 (Zvknha SEW=32: "abc" & 2-block)
    // ------------------------------------------------------------------------
    {
        static const uint32_t K256[64] = {
            0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
            0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
            0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
            0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
            0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
            0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
            0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
            0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2
        };

        auto sha256_hw = [&](const std::string& msg) -> std::string {
            std::vector<uint8_t> buf(msg.begin(), msg.end());
            uint64_t bitlen = uint64_t(buf.size()) * 8ULL;
            buf.push_back(0x80);
            while ((buf.size() % 64) != 56) buf.push_back(0x00);
            for (int i = 7; i >= 0; --i) buf.push_back(uint8_t((bitlen >> (i * 8)) & 0xFF));

            uint32_t H[8] = {
                0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
                0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19
            };
            for (size_t off = 0; off < buf.size(); off += 64) {
                uint32_t W[64];
                for (int i = 0; i < 16; ++i) {
                    W[i] = (uint32_t(buf[off + i*4 + 0]) << 24) |
                           (uint32_t(buf[off + i*4 + 1]) << 16) |
                           (uint32_t(buf[off + i*4 + 2]) << 8)  |
                           (uint32_t(buf[off + i*4 + 3]));
                }
                // Hardware message schedule via OP_VSHA2MS (4 words at a time!)
                for (int t = 16; t < 64; t += 4) {
                    U128 vd_w  = {W[t-16], W[t-15], W[t-14], W[t-13]};
                    U128 vs2_w = {W[t-12], W[t-7],  W[t-6],  W[t-5]};
                    U128 vs1_w = {W[t-4],  0,       W[t-2],  W[t-1]};
                    U128 res   = c.exec(OP_VSHA2MS, 2, vd_w, vs2_w, vs1_w);
                    W[t+0] = res[0]; W[t+1] = res[1]; W[t+2] = res[2]; W[t+3] = res[3];
                }
                // Hardware compression via OP_VSHA2CL + OP_VSHA2CH (4 rounds per pair!)
                // State convention: abef = {f, e, b, a}, cdgh = {h, g, d, c}
                U128 abef = {H[5], H[4], H[1], H[0]};
                U128 cdgh = {H[7], H[6], H[3], H[2]};
                for (int t = 0; t < 64; t += 4) {
                    U128 wk = {W[t+0]+K256[t+0], W[t+1]+K256[t+1],
                               W[t+2]+K256[t+2], W[t+3]+K256[t+3]};
                    cdgh = c.exec(OP_VSHA2CL, 2, cdgh, abef, wk);
                    abef = c.exec(OP_VSHA2CH, 2, abef, cdgh, wk);
                }
                H[0] += abef[3]; H[1] += abef[2]; H[2] += cdgh[3]; H[3] += cdgh[2];
                H[4] += abef[1]; H[5] += abef[0]; H[6] += cdgh[1]; H[7] += cdgh[0];
            }
            char out[65];
            for (int i = 0; i < 8; ++i) std::snprintf(out + i * 8, 9, "%08x", H[i]);
            return std::string(out);
        };

        std::string d1 = sha256_hw("abc");
        std::string d2 = sha256_hw("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq");
        CHECK(d1 == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
              "3D: FIPS-180-4 SHA-256(\"abc\") exact (%s)", d1.c_str());
        CHECK(d2 == "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1",
              "3D: FIPS-180-4 SHA-256 2-block exact (%s)", d2.c_str());
    }

    // ------------------------------------------------------------------------
    // 3E. Official NIST FIPS-180-4 SHA-512 (Zvknhb SEW=64, 256-bit LMUL=2)
    // ------------------------------------------------------------------------
    {
        static const uint64_t K512[80] = {
            0x428a2f98d728ae22ULL,0x7137449123ef65cdULL,0xb5c0fbcfec4d3b2fULL,0xe9b5dba58189dbbcULL,
            0x3956c25bf348b538ULL,0x59f111f1b605d019ULL,0x923f82a4af194f9bULL,0xab1c5ed5da6d8118ULL,
            0xd807aa98a3030242ULL,0x12835b0145706fbeULL,0x243185be4ee4b28cULL,0x550c7dc3d5ffb4e2ULL,
            0x72be5d74f27b896fULL,0x80deb1fe3b1696b1ULL,0x9bdc06a725c71235ULL,0xc19bf174cf692694ULL,
            0xe49b69c19ef14ad2ULL,0xefbe4786384f25e3ULL,0x0fc19dc68b8cd5b5ULL,0x240ca1cc77ac9c65ULL,
            0x2de92c6f592b0275ULL,0x4a7484aa6ea6e483ULL,0x5cb0a9dcbd41fbd4ULL,0x76f988da831153b5ULL,
            0x983e5152ee66dfabULL,0xa831c66d2db43210ULL,0xb00327c898fb213fULL,0xbf597fc7beef0ee4ULL,
            0xc6e00bf33da88fc2ULL,0xd5a79147930aa725ULL,0x06ca6351e003826fULL,0x142929670a0e6e70ULL,
            0x27b70a8546d22ffcULL,0x2e1b21385c26c926ULL,0x4d2c6dfc5ac42aedULL,0x53380d139d95b3dfULL,
            0x650a73548baf63deULL,0x766a0abb3c77b2a8ULL,0x81c2c92e47edaee6ULL,0x92722c851482353bULL,
            0xa2bfe8a14cf10364ULL,0xa81a664bbc423001ULL,0xc24b8b70d0f89791ULL,0xc76c51a30654be30ULL,
            0xd192e819d6ef5218ULL,0xd69906245565a910ULL,0xf40e35855771202aULL,0x106aa07032bbd1b8ULL,
            0x19a4c116b8d2d0c8ULL,0x1e376c085141ab53ULL,0x2748774cdf8eeb99ULL,0x34b0bcb5e19b48a8ULL,
            0x391c0cb3c5c95a63ULL,0x4ed8aa4ae3418acbULL,0x5b9cca4f7763e373ULL,0x682e6ff3d6b2b8a3ULL,
            0x748f82ee5defb2fcULL,0x78a5636f43172f60ULL,0x84c87814a1f0ab72ULL,0x8cc702081a6439ecULL,
            0x90befffa23631e28ULL,0xa4506cebde82bde9ULL,0xbef9a3f7b2c67915ULL,0xc67178f2e372532bULL,
            0xca273eceea26619cULL,0xd186b8c721c0c207ULL,0xeada7dd6cde0eb1eULL,0xf57d4f7fee6ed178ULL,
            0x06f067aa72176fbaULL,0x0a637dc5a2c898a6ULL,0x113f9804bef90daeULL,0x1b710b35131c471bULL,
            0x28db77f523047d84ULL,0x32caab7b40c72493ULL,0x3c9ebe0a15c9bebcULL,0x431d67c49c100d4cULL,
            0x4cc5d4becb3e42b6ULL,0x597f299cfc657e2aULL,0x5fcb6fab3ad6faecULL,0x6c44198c4a475817ULL
        };
        auto pack64 = [](uint64_t lo, uint64_t hi) -> U128 {
            return {uint32_t(lo), uint32_t(lo >> 32), uint32_t(hi), uint32_t(hi >> 32)};
        };
        auto unpack64 = [](const U128& u, uint64_t& lo, uint64_t& hi) {
            lo = uint64_t(u[0]) | (uint64_t(u[1]) << 32);
            hi = uint64_t(u[2]) | (uint64_t(u[3]) << 32);
        };

        std::vector<uint8_t> buf = {'a', 'b', 'c', 0x80};
        while (buf.size() < 127) buf.push_back(0x00);
        buf.push_back(24); // 3 bytes = 24 bits

        uint64_t W[80];
        for (int i = 0; i < 16; ++i) {
            uint64_t v = 0;
            for (int b = 0; b < 8; ++b) v = (v << 8) | buf[i * 8 + b];
            W[i] = v;
        }
        for (int t = 16; t < 80; t += 4) {
            U128 hi_r;
            U128 lo_r = c.exec(OP_VSHA2MS, 3,
                               pack64(W[t-16], W[t-15]), pack64(W[t-12], W[t-7]),
                               pack64(W[t-4],  0ULL),    1, &hi_r,
                               pack64(W[t-14], W[t-13]), pack64(W[t-6],  W[t-5]),
                               pack64(W[t-2],  W[t-1]));
            unpack64(lo_r, W[t+0], W[t+1]);
            unpack64(hi_r, W[t+2], W[t+3]);
        }
        uint64_t H[8] = {
            0x6a09e667f3bcc908ULL, 0xbb67ae8584caa73bULL, 0x3c6ef372fe94f82bULL, 0xa54ff53a5f1d36f1ULL,
            0x510e527fade682d1ULL, 0x9b05688c2b3e6c1fULL, 0x1f83d9abfb41bd6bULL, 0x5be0cd19137e2179ULL
        };
        U128 abef_lo = pack64(H[5], H[4]), abef_hi = pack64(H[1], H[0]);
        U128 cdgh_lo = pack64(H[7], H[6]), cdgh_hi = pack64(H[3], H[2]);
        for (int t = 0; t < 80; t += 4) {
            U128 wk_lo = pack64(W[t+0]+K512[t+0], W[t+1]+K512[t+1]);
            U128 wk_hi = pack64(W[t+2]+K512[t+2], W[t+3]+K512[t+3]);
            cdgh_lo = c.exec(OP_VSHA2CL, 3, cdgh_lo, abef_lo, wk_lo, 1, &cdgh_hi, cdgh_hi, abef_hi, wk_hi);
            abef_lo = c.exec(OP_VSHA2CH, 3, abef_lo, cdgh_lo, wk_lo, 1, &abef_hi, abef_hi, cdgh_hi, wk_hi);
        }
        uint64_t a, b, cc, d, e, f, g, h;
        unpack64(abef_hi, b, a); unpack64(abef_lo, f, e);
        unpack64(cdgh_hi, d, cc); unpack64(cdgh_lo, h, g);
        H[0] += a; H[1] += b; H[2] += cc; H[3] += d;
        H[4] += e; H[5] += f; H[6] += g;  H[7] += h;
        char out[129];
        for (int i = 0; i < 8; ++i) std::snprintf(out + i * 16, 17, "%016llx", (unsigned long long)H[i]);
        CHECK(std::string(out) ==
              "ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a"
              "2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f",
              "3E: FIPS-180-4 SHA-512(\"abc\") 256-bit LMUL=2 exact (%s)", out);
    }

    // ------------------------------------------------------------------------
    // 3F. Official GB/T 32907 SM4 32-round vector via hardware OP_VSM4R + Zkt DIEL
    // ------------------------------------------------------------------------
    {
        // Standard SM4 round keys for K = 01234567 89abcdef fedcba98 76543210
        static const uint32_t SM4_RK[32] = {
            0xf12186f9,0x41662b61,0x5a6ab19a,0x7ba92077,0x367360f4,0x776a0c61,0xb6bb89b3,0x24763151,
            0xa520307c,0xb7584dbd,0xc30753ed,0x7ee55b57,0x6988608c,0x30d895b7,0x44ba14af,0x104495a1,
            0xd120b428,0x73b55fa3,0xcc874966,0x92244439,0xe89e641f,0x98ca015a,0xc7159060,0x99e1fd2e,
            0xb79bd80c,0x1d2115b0,0x0e228aeb,0xf1780c81,0x428d3654,0x62293496,0x01cf72e5,0x9124a012
        };
        U128 st = {0x01234567U, 0x89abcdefU, 0xfedcba98U, 0x76543210U};
        for (int r = 0; r < 32; r += 4) {
            U128 rk = {SM4_RK[r+0], SM4_RK[r+1], SM4_RK[r+2], SM4_RK[r+3]};
            st = c.exec(OP_VSM4R, 2, st, rk);
        }
        // Final SM4 output reverses the 4 words: {X35, X34, X33, X32}
        CHECK(st[3] == 0x681edf34U && st[2] == 0xd206965eU &&
              st[1] == 0x86b3e94fU && st[0] == 0x536e4246U,
              "3F: GB/T 32907 SM4 32-round encrypt exact (%08x%08x%08x%08x)",
              st[3], st[2], st[1], st[0]);

        // Zkt DIEL: verify EVERY single opcode 0..15 has identical 2-cycle latency for zero vs dense!
        bool diel_ok = true;
        for (uint8_t op = 0; op < 16; ++op) {
            uint8_t sew = (op <= 1) ? 3 : 2;
            uint8_t rcon = (op == OP_VAESKF2) ? 2 : 1;
            int lat0 = 0, lat1 = 0;
            bool ill0 = false, ill1 = false;
            c.exec(op, sew, {0,0,0,0}, {0,0,0,0}, {0,0,0,0}, rcon, nullptr, {0,0,0,0}, {0,0,0,0}, {0,0,0,0}, &lat0, &ill0);
            c.exec(op, sew, {0xA5A5A5A5U,0x5A5A5A5AU,0xF0F0F0F0U,0x0F0F0F0FU},
                   {0xDEADBEEFU,0xCAFEBABEU,0x12345678U,0x9ABCDEF0U},
                   {0xFFFFFFFFU,0xEEEEEEEEU,0xDDDDDDDDU,0xCCCCCCCCU},
                   rcon, nullptr, {0,0,0,0}, {0,0,0,0}, {0,0,0,0}, &lat1, &ill1);
            if (lat0 != 2 || lat1 != 2 || ill0 || ill1) diel_ok = false;
        }
        CHECK(diel_ok, "3G: Zkt DIEL exact 2-cycle latency invariant across all 16 ops (0..15)");
    }
}

} // namespace suite_crypto

// ============================================================================
// Suite 4: Zicfilp & Memory-Backed Zicfiss Shadow-Stack Bus Handshake
// ============================================================================
namespace suite_cfi {

static void step(Vmosaic_cfi_unit& dut) {
    dut.clk = 0; dut.eval();
    dut.clk = 1; dut.eval();
}

static void clear_inputs(Vmosaic_cfi_unit& dut) {
    dut.priv_mode_i             = 1;
    dut.lpe_en_i                = 1;
    dut.sse_en_i                = 1;
    dut.insn_valid_i            = 0;
    dut.insn_is_indirect_call_i = 0;
    dut.insn_is_lpad_i          = 0;
    dut.lpad_imm20_i            = 0;
    dut.reg_x7_val_i            = 0;
    dut.trap_enter_i            = 0;
    dut.trap_return_i           = 0;
    dut.trap_return_pelp_i      = 0;
    dut.ss_push_valid_i         = 0;
    dut.ss_push_link_val_i      = 0;
    dut.ss_popchk_valid_i       = 0;
    dut.ss_popchk_link_val_i    = 0;
    dut.ss_rdp_valid_i          = 0;
    dut.ss_csr_write_i          = 0;
    dut.ss_csr_wdata_i          = 0;
    dut.mem_access_valid_i      = 0;
    dut.mem_access_is_ss_op_i   = 0;
    dut.mem_access_is_store_i   = 0;
    dut.pte_is_shadow_stack_i   = 0;
    dut.ss_bus_en_i             = 1;
    dut.ss_amoswap_valid_i      = 0;
    dut.ss_amoswap_addr_i       = 0;
    dut.ss_amoswap_wdata_i      = 0;
    dut.ss_mem_req_ready_i      = 1;
    dut.ss_mem_rsp_valid_i      = 0;
    dut.ss_mem_rsp_rdata_i      = 0;
    dut.ss_mem_rsp_fault_i      = 0;
    dut.ss_mem_rsp_pte_ss_i     = 1;
}

static void run() {
    std::printf("--- Suite 4: Zicfilp + Memory-Backed Zicfiss Shadow-Stack Bus ---\n");
    Vmosaic_cfi_unit dut;
    std::unordered_map<uint64_t, uint64_t> ss_ram;

    clear_inputs(dut);
    dut.rst_n = 0;
    for (int i = 0; i < 3; ++i) step(dut);
    dut.rst_n = 1;
    step(dut);

    // 4A. Zicfilp: indirect call -> ELP=1, matching LPAD -> ELP=0, mismatch -> scause=18,tval=2
    clear_inputs(dut);
    dut.insn_valid_i = 1; dut.insn_is_indirect_call_i = 1;
    step(dut);
    clear_inputs(dut); dut.eval();
    CHECK(dut.elp_state_o == 1, "4A: Zicfilp indirect call sets ELP=1");

    dut.insn_valid_i = 1; dut.insn_is_lpad_i = 1; dut.lpad_imm20_i = 0x55AA1; dut.reg_x7_val_i = 0x11111000ULL;
    dut.eval();
    CHECK(dut.cfi_exc_valid_o == 1 && dut.cfi_exc_cause_o == 18 && dut.cfi_exc_tval_o == 2ULL,
          "4A: Zicfilp LPAD label mismatch raises scause=18, tval=2");

    dut.reg_x7_val_i = 0x55AA1000ULL;
    step(dut);
    clear_inputs(dut); dut.eval();
    CHECK(dut.elp_state_o == 0 && dut.cfi_exc_valid_o == 0,
          "4A: Zicfilp matching LPAD clears ELP=0 cleanly");

    // Helper: run a memory-backed shadow-stack bus op to completion
    auto drive_bus_to_done = [&](bool pte_ss, bool bus_fault) -> std::pair<bool, uint8_t> {
        bool saw_done = false, saw_exc = false;
        uint8_t exc_cause = 0;
        bool pend = false;
        uint64_t pend_rdata = 0;
        for (int cyc = 0; cyc < 16; ++cyc) {
            dut.ss_mem_rsp_valid_i  = pend ? 1 : 0;
            dut.ss_mem_rsp_rdata_i  = pend_rdata;
            dut.ss_mem_rsp_fault_i  = bus_fault ? 1 : 0;
            dut.ss_mem_rsp_pte_ss_i = pte_ss ? 1 : 0;
            dut.clk = 0; dut.eval();
            bool req_fire = dut.ss_mem_req_valid_o && dut.ss_mem_req_ready_i;
            uint8_t  op   = dut.ss_mem_req_op_o;
            uint64_t addr = dut.ss_mem_req_addr_o;
            uint64_t wd   = dut.ss_mem_req_wdata_o;
            dut.clk = 1; dut.eval();
            dut.ss_push_valid_i    = 0;
            dut.ss_popchk_valid_i  = 0;
            dut.ss_amoswap_valid_i = 0;
            if (req_fire) {
                if (op == 1) { // WRITE (SSPUSH)
                    if (pte_ss && !bus_fault) ss_ram[addr] = wd;
                    pend_rdata = wd;
                } else if (op == 0) { // READ (SSPOPCHK)
                    pend_rdata = ss_ram[addr];
                } else if (op == 2) { // AMOSWAP
                    pend_rdata = ss_ram[addr];
                    if (pte_ss && !bus_fault) ss_ram[addr] = wd;
                }
                pend = true;
            } else {
                pend = false;
            }
            if (dut.cfi_exc_valid_o) { saw_exc = true; exc_cause = dut.cfi_exc_cause_o; break; }
            if (dut.ss_op_done_o)    { saw_done = true; break; }
        }
        clear_inputs(dut);
        return {saw_done && !saw_exc, exc_cause};
    };

    // Initialize SSP = 0x80010000 via CSR write
    clear_inputs(dut);
    dut.ss_csr_write_i = 1; dut.ss_csr_wdata_i = 0x80010000ULL;
    step(dut);
    clear_inputs(dut); dut.eval();
    CHECK(dut.ssp_o == 0x80010000ULL, "4B: Zicfiss SSP CSR initialized to 0x80010000");

    // 4B. Memory-backed SSPUSH -> writes RAM[ssp-8] and decrements ssp by 8
    dut.ss_push_valid_i = 1; dut.ss_push_link_val_i = 0x8000CAFE00001234ULL;
    auto p_res = drive_bus_to_done(true, false);
    CHECK(p_res.first && dut.ssp_o == 0x8000FFF8ULL && ss_ram[0x8000FFF8ULL] == 0x8000CAFE00001234ULL,
          "4B: Memory-backed SSPUSH wrote shadow RAM[0x8000FFF8] and decremented SSP");

    // 4C. Memory-backed SSPOPCHK with TAMPERED link -> raises scause=18, tval=3, SSP unchanged!
    dut.ss_popchk_valid_i = 1; dut.ss_popchk_link_val_i = 0x8000BAD000009999ULL;
    auto pop_bad = drive_bus_to_done(true, false);
    CHECK(!pop_bad.first && pop_bad.second == 18 && dut.ssp_o == 0x8000FFF8ULL,
          "4C: Memory-backed SSPOPCHK caught ROP mismatch (cause=%u, SSP preserved=0x%llx)",
          pop_bad.second, (unsigned long long)dut.ssp_o);

    // 4D. Memory-backed SSPOPCHK with matching link -> succeeds and increments SSP back to 0x80010000!
    dut.ss_popchk_valid_i = 1; dut.ss_popchk_link_val_i = 0x8000CAFE00001234ULL;
    auto pop_ok = drive_bus_to_done(true, false);
    CHECK(pop_ok.first && dut.ssp_o == 0x80010000ULL,
          "4D: Memory-backed SSPOPCHK matching link incremented SSP back to 0x80010000");

    // 4E. Memory-backed SSAMOSWAP.D atomic swap + misalignment (6) + non-SS PTE (15) + access fault (7)
    ss_ram[0x80020000ULL] = 0x1122334455667788ULL;
    dut.ss_amoswap_valid_i = 1;
    dut.ss_amoswap_addr_i  = 0x80020000ULL;
    dut.ss_amoswap_wdata_i = 0xAABBCCDDEEFF0011ULL;
    auto amo_ok = drive_bus_to_done(true, false);
    CHECK(amo_ok.first && dut.ss_amoswap_rdata_o == 0x1122334455667788ULL &&
          ss_ram[0x80020000ULL] == 0xAABBCCDDEEFF0011ULL,
          "4E: Memory-backed SSAMOSWAP.D atomically swapped shadow-stack token");

    // Misaligned SSAMOSWAP.D -> scause=6 immediately (combinational) and 0 bus traffic!
    clear_inputs(dut);
    dut.ss_amoswap_valid_i = 1;
    dut.ss_amoswap_addr_i  = 0x80020004ULL; // not 8B aligned!
    dut.ss_amoswap_wdata_i = 0x1234ULL;
    dut.eval();
    const bool mis_exc_ok = (dut.cfi_exc_valid_o == 1 && dut.cfi_exc_cause_o == 6 &&
                             dut.cfi_exc_tval_o == 0x80020004ULL);
    step(dut);
    clear_inputs(dut); dut.eval();
    CHECK(mis_exc_ok && !dut.ss_mem_req_valid_o && !dut.ss_busy_o,
          "4F: Unaligned SSAMOSWAP.D raises Store/AMO Misaligned (scause=6) with 0 bus traffic");

    // Non-shadow-stack PTE on SSPUSH -> scause=15!
    dut.ss_push_valid_i = 1; dut.ss_push_link_val_i = 0x5555ULL;
    auto pte_flt = drive_bus_to_done(false /*pte_ss=0*/, false);
    CHECK(!pte_flt.first && pte_flt.second == 15 && dut.ssp_o == 0x80010000ULL,
          "4G: Non-shadow-stack PTE on SSPUSH raises Store/AMO Page Fault (scause=15)");

    // Bus/PMP access fault on SSPUSH -> scause=7!
    dut.ss_push_valid_i = 1; dut.ss_push_link_val_i = 0x6666ULL;
    auto acc_flt = drive_bus_to_done(true, true /*bus_fault=1*/);
    CHECK(!acc_flt.first && acc_flt.second == 7 && dut.ssp_o == 0x80010000ULL,
          "4H: Bus/PMP denial on SSPUSH raises Store/AMO Access Fault (scause=7)");
}

} // namespace suite_cfi

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    suite_mmu::run();
    suite_smepmp::run();
    suite_crypto::run();
    suite_cfi::run();

    std::printf("========================================================================\n");
    std::printf("Wave 22 MMU/Security/Crypto/CFI Suite: %d PASS, %d FAIL\n", g_pass, g_fail);
    std::printf("========================================================================\n");
    return (g_fail == 0) ? 0 : 1;
}
