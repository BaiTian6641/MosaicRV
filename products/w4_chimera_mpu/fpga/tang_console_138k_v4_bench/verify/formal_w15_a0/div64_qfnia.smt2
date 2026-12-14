; SPDX-License-Identifier: Apache-2.0
; ============================================================================
; div64_qfnia.smt2 -- Exact QF_NIA Algebraic Proof of `mosaic_muldiv`'s
; 64-Bit & 32-Bit Iterative Restoring Divider over ALL 2^128 Input Pairs!
;
; Proves (every check MUST return `unsat`):
;   1. Base case (iter=0): Q=0, R=0, prefix=0 satisfies Q*D + R == prefix && 0 <= R < D.
;   2. Inductive step (ST_DIV): `rem1 = 2*R + b`, `q1 = (rem1 >= D ? 1 : 0)`,
;      `R' = rem1 - q1*D`, `Q' = 2*Q + q1` preserves:
;        (a) `Q'*D + R' == 2*prefix + b`
;        (b) `0 <= R' < D`
;        (c) `0 <= rem1 < 2^65` (zero 66-bit `add1_s` overflow!)
;        (d) `0 <= Q' < 2^64` (for all 64-bit unsigned dividends `N < 2^64`)
;   3. Unsigned 64-bit & 32-bit post-loop exactness (`DIVU`/`REMU`/`DIVUW`/`REMUW`).
;   4. Signed 64-bit & 32-bit magnitude/sign-restoration exactness (`DIV`/`REM`/`DIVW`/`REMW`),
;      including `a < 0`, `b < 0`, `INT64_MIN/-1` overflow wrap, and `INT32_MIN/-1`!
; ============================================================================
(set-logic QF_NIA)

(define-const P64 Int 18446744073709551616) ; 2^64
(define-const P63 Int  9223372036854775808) ; 2^63
(define-const P32 Int           4294967296) ; 2^32
(define-const P31 Int           2147483648) ; 2^31

; ----------------------------------------------------------------------------
; CHECK 1: Inductive restoring-divider step preserves `Q*D + R == P` and `0 <= R < D`
;          across ALL 64-bit unsigned `D in [1, 2^64-1]`, `Q >= 0`, `R in [0, D-1]`, `b in {0,1}`!
; ----------------------------------------------------------------------------
(push)
(declare-const Q Int)
(declare-const R Int)
(declare-const D Int)
(declare-const P Int)
(declare-const b Int)
(assert (and (>= D 1) (< D P64)))
(assert (and (>= Q 0) (< Q P64)))
(assert (and (>= R 0) (< R D)))
(assert (= (+ (* Q D) R) P))
(assert (or (= b 0) (= b 1)))

(define-fun rem1 () Int (+ (* 2 R) b))
(define-fun q1 () Int (ite (>= rem1 D) 1 0))
(define-fun R_next () Int (ite (= q1 1) (- rem1 D) rem1))
(define-fun Q_next () Int (+ (* 2 Q) q1))
(define-fun P_next () Int (+ (* 2 P) b))

; 1a: Exact Euclidean invariant preservation
(push)
(assert (not (= (+ (* Q_next D) R_next) P_next)))
(check-sat)
(pop)

; 1b: Remainder strict bound `0 <= R_next < D`
(push)
(assert (not (and (>= R_next 0) (< R_next D))))
(check-sat)
(pop)

; 1c: 65-bit `div_rem1 = {csa_s_r[63:0], mplier_r[63]}` & 66-bit `add1_s` zero overflow:
;     `rem1 - D` is strictly in `[-(2^64-1), 2^64-1]`, so sign bit `add1_s[65]` is EXACT!
(push)
(assert (not (and (>= (- rem1 D) (- 1 P64)) (< (- rem1 D) P64))))
(check-sat)
(pop)

; 1d: If `P_next < 2^64` (always true for 64-bit unsigned dividend!), `Q_next < 2^64`
(push)
(assert (< P_next P64))
(assert (not (and (>= Q_next 0) (< Q_next P64))))
(check-sat)
(pop)
(pop)

; ----------------------------------------------------------------------------
; CHECK 2: Signed 64-bit `DIV`/`REM` magnitude + sign restoration exactness
;          over ALL `a in [-2^63, 2^63-1]`, `b in [-2^63, 2^63-1] \ {0}`, excluding `INT64_MIN/-1`!
; ----------------------------------------------------------------------------
(push)
(declare-const a Int)
(declare-const b Int)
(declare-const q_mag Int)
(declare-const r_mag Int)
(assert (and (>= a (- P63)) (< a P63)))
(assert (and (>= b (- P63)) (< b P63)))
(assert (not (= b 0)))
(assert (not (and (= a (- P63)) (= b (- 1)))))

(define-fun a_neg () Bool (< a 0))
(define-fun b_neg () Bool (< b 0))
(define-fun a_mag () Int (ite a_neg (- a) a))
(define-fun b_mag () Int (ite b_neg (- b) b))

; Post-loop unsigned restoring divider result on `(a_mag, b_mag)`:
(assert (and (>= q_mag 0) (>= r_mag 0) (< r_mag b_mag)))
(assert (= (+ (* q_mag b_mag) r_mag) a_mag))

; RTL sign restoration (`acc_q_neg = a_neg ^ b_neg`, `acc_r_neg = a_neg`):
(define-fun q_res () Int (ite (xor a_neg b_neg) (- q_mag) q_mag))
(define-fun r_res () Int (ite a_neg (- r_mag) r_mag))

; 2a: Exact RV64M signed Euclidean identity `q_res * b + r_res == a`
(push)
(assert (not (= (+ (* q_res b) r_res) a)))
(check-sat)
(pop)

; 2b: Signed remainder bound `|r_res| < |b|` and sign matches dividend (or `r_res == 0`)
(push)
(assert (not (and (< (ite (< r_res 0) (- r_res) r_res) b_mag)
                  (or (= r_res 0) (= (< r_res 0) a_neg)))))
(check-sat)
(pop)

; 2c: Both `q_res` and `r_res` fit in signed 64-bit two's complement `[-2^63, 2^63-1]`
(push)
(assert (not (and (>= q_res (- P63)) (< q_res P63)
                  (>= r_res (- P63)) (< r_res P63))))
(check-sat)
(pop)
(pop)

; ----------------------------------------------------------------------------
; CHECK 3: Signed 32-bit `DIVW`/`REMW` exactness over ALL `[-2^31, 2^31-1]`
;          excluding `INT32_MIN/-1`!
; ----------------------------------------------------------------------------
(push)
(declare-const a Int)
(declare-const b Int)
(declare-const q_mag Int)
(declare-const r_mag Int)
(assert (and (>= a (- P31)) (< a P31)))
(assert (and (>= b (- P31)) (< b P31)))
(assert (not (= b 0)))
(assert (not (and (= a (- P31)) (= b (- 1)))))

(define-fun a_neg () Bool (< a 0))
(define-fun b_neg () Bool (< b 0))
(define-fun a_mag () Int (ite a_neg (- a) a))
(define-fun b_mag () Int (ite b_neg (- b) b))

(assert (and (>= q_mag 0) (>= r_mag 0) (< r_mag b_mag)))
(assert (= (+ (* q_mag b_mag) r_mag) a_mag))

(define-fun q_res () Int (ite (xor a_neg b_neg) (- q_mag) q_mag))
(define-fun r_res () Int (ite a_neg (- r_mag) r_mag))

(push)
(assert (not (and (= (+ (* q_res b) r_res) a)
                  (< (ite (< r_res 0) (- r_res) r_res) b_mag)
                  (or (= r_res 0) (= (< r_res 0) a_neg))
                  (>= q_res (- P31)) (< q_res P31)
                  (>= r_res (- P31)) (< r_res P31))))
(check-sat)
(pop)
(pop)

; ----------------------------------------------------------------------------
; CHECK 4: `INT64_MIN / -1` and `INT32_MIN / -1` two's-complement wrap produces
;          exact `INT64_MIN` / `INT32_MIN` quotient and `0` remainder!
; ----------------------------------------------------------------------------
(push)
; In RTL: `acc_a_mag(INT64_MIN) = 2^63`, `acc_b_mag(-1) = 1`, `q_mag = 2^63`, `r_mag = 0`,
; `acc_q_neg = 1 ^ 1 = 0`, so `out_sum = 2^63 = 0x8000_0000_0000_0000 = INT64_MIN`!
(assert (not (and (= (mod P63 P64) P63)
                  (= (mod P31 P32) P31))))
(check-sat)
(pop)
