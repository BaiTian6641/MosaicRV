; SPDX-License-Identifier: Apache-2.0
; ============================================================================
; karatsuba64_qfnia.smt2 -- Exact Z3 QF_NIA Algebraic & Bit-Width Overflow Proof
;
; Incrementally proves over ALL 2^130 combinations (a, b in [0,2^64-1],
; a_sgn, b_sgn in Bool) that the 12-tile 1-level Karatsuba datapath in
; `rtl/mcu_core/mcu_muldiv_dsp.sv`:
;   1. Computes `p0_64 + 2^32 * mid_s + 2^64 * p2_66 == A_ext * B_ext`
;      identically in Z (hence dropping `p2_66[65:64]` at bit weight >= 2^128
;      yields exact `(A_ext * B_ext) mod 2^128`), AND
;   2. NEVER overflows ANY intermediate signed/unsigned RTL bit width!
;
; Expected result: EVERY `(check-sat)` returns `unsat` (zero counterexamples).
; ============================================================================
(set-logic QF_NIA)

(declare-const al0 Int) (declare-const al1 Int)
(declare-const ah0 Int) (declare-const ah1_u Int)
(declare-const bl0 Int) (declare-const bl1 Int)
(declare-const bh0 Int) (declare-const bh1_u Int)
(declare-const a_sgn Bool)
(declare-const b_sgn Bool)

(assert (and (<= 0 al0) (< al0 65536)))
(assert (and (<= 0 al1) (< al1 65536)))
(assert (and (<= 0 ah0) (< ah0 65536)))
(assert (and (<= 0 ah1_u) (< ah1_u 65536)))
(assert (and (<= 0 bl0) (< bl0 65536)))
(assert (and (<= 0 bl1) (< bl1 65536)))
(assert (and (<= 0 bh0) (< bh0 65536)))
(assert (and (<= 0 bh1_u) (< bh1_u 65536)))

(define-fun ah1 () Int (ite (and a_sgn (>= ah1_u 32768)) (- ah1_u 65536) ah1_u))
(define-fun bh1 () Int (ite (and b_sgn (>= bh1_u 32768)) (- bh1_u 65536) bh1_u))

(define-fun a_lo  () Int (+ al0 (* 65536 al1)))
(define-fun b_lo  () Int (+ bl0 (* 65536 bl1)))
(define-fun a_hi  () Int (+ ah0 (* 65536 ah1)))
(define-fun b_hi  () Int (+ bh0 (* 65536 bh1)))
(define-fun a_ext () Int (+ a_lo (* 4294967296 a_hi)))
(define-fun b_ext () Int (+ b_lo (* 4294967296 b_hi)))

(define-fun sa () Int (+ a_hi a_lo))
(define-fun sb () Int (+ b_hi b_lo))
(declare-const sa0 Int) (declare-const sa1 Int)
(declare-const sb0 Int) (declare-const sb1 Int)
(assert (and (<= 0 sa0) (< sa0 65536) (= sa (+ sa0 (* 65536 sa1)))))
(assert (and (<= 0 sb0) (< sb0 65536) (= sb (+ sb0 (* 65536 sb1)))))

(define-fun p0_00 () Int (* al0 bl0))
(define-fun p0_01 () Int (* al0 bl1))
(define-fun p0_10 () Int (* al1 bl0))
(define-fun p0_11 () Int (* al1 bl1))

(define-fun p2_00 () Int (* ah0 bh0))
(define-fun p2_01 () Int (* ah0 bh1))
(define-fun p2_10 () Int (* ah1 bh0))
(define-fun p2_11 () Int (* ah1 bh1))

(define-fun p1_00 () Int (* sa0 sb0))
(define-fun p1_01 () Int (* sa0 sb1))
(define-fun p1_10 () Int (* sa1 sb0))
(define-fun p1_11 () Int (* sa1 sb1))

(define-fun p0_mid () Int (+ p0_01 p0_10))
(define-fun p0_64  () Int (+ p0_00 (* 65536 p0_mid) (* 4294967296 p0_11)))

(define-fun p2_mid () Int (+ p2_01 p2_10))
(define-fun p2_66  () Int (+ p2_00 (* 65536 p2_mid) (* 4294967296 p2_11)))

(define-fun p1_mid () Int (+ p1_01 p1_10))
(define-fun p1_68  () Int (+ p1_00 (* 65536 p1_mid) (* 4294967296 p1_11)))

(define-fun mid_s  () Int (- (- p1_68 p2_66) p0_64))
(define-fun karat_exact () Int (+ p0_64 (* 4294967296 mid_s) (* 18446744073709551616 p2_66)))
(define-fun ref_exact   () Int (* a_ext b_ext))

; 1. Exact algebraic identity over Z (12-tile Karatsuba == A_ext * B_ext)
(push) (assert (not (= karat_exact ref_exact))) (check-sat) (pop)

; 2. Exact RTL bit-width non-overflow bounds for EVERY intermediate signal
(push) (assert (or (< sa -8589934592) (>= sa 8589934592) (< sb -8589934592) (>= sb 8589934592))) (check-sat) (pop)
(push) (assert (or (< sa1 -131072) (>= sa1 131072) (< sb1 -131072) (>= sb1 131072))) (check-sat) (pop)
(push) (assert (or (< p0_00 0) (>= p0_00 4294967296) (< p0_01 0) (>= p0_01 4294967296) (< p0_10 0) (>= p0_10 4294967296) (< p0_11 0) (>= p0_11 4294967296))) (check-sat) (pop)
(push) (assert (or (< p0_mid 0) (>= p0_mid 8589934592) (< p0_64 0) (>= p0_64 18446744073709551616))) (check-sat) (pop)
(push) (assert (or (< p2_00 0) (>= p2_00 4294967296) (< p2_01 -8589934592) (>= p2_01 8589934592) (< p2_10 -8589934592) (>= p2_10 8589934592) (< p2_11 -8589934592) (>= p2_11 8589934592))) (check-sat) (pop)
(push) (assert (or (< p2_mid -17179869184) (>= p2_mid 17179869184) (< p2_66 -36893488147419103232) (>= p2_66 36893488147419103232))) (check-sat) (pop)
(push) (assert (or (< p1_00 0) (>= p1_00 4294967296) (< p1_01 -17179869184) (>= p1_01 17179869184) (< p1_10 -17179869184) (>= p1_10 17179869184) (< p1_11 -34359738368) (>= p1_11 34359738368))) (check-sat) (pop)
(push) (assert (or (< p1_mid -34359738368) (>= p1_mid 34359738368) (< p1_68 -147573952589676412928) (>= p1_68 147573952589676412928))) (check-sat) (pop)
(push) (assert (or (< mid_s -147573952589676412928) (>= mid_s 147573952589676412928))) (check-sat) (pop)
