#!/usr/bin/env node
// SPDX-License-Identifier: Apache-2.0
// Node.js V8 Bit-Exact Reference Oracle for Tang Console 138K v3 W3C 3D + v128 SIMD WebAssembly.

const fs = require("fs");
const path = require("path");

function crc32c(buf, start, end) {
  let c = 0xFFFFFFFF >>> 0;
  for (let i = start; i < end; i++) {
    c = (c ^ buf[i]) >>> 0;
    for (let b = 0; b < 8; b++) {
      c = (c & 1) ? (((c >>> 1) ^ 0x82F63B78) >>> 0) : (c >>> 1);
    }
  }
  return (~c) >>> 0;
}

const dir = __dirname;
const wasm3dBytes     = fs.readFileSync(path.join(dir, "render_3d.wasm"));
const wasmOobBytes    = fs.readFileSync(path.join(dir, "attack_oob.wasm"));
const wasmWrap32Bytes = fs.readFileSync(path.join(dir, "attack_wrap32.wasm"));
const wasmDosBytes    = fs.readFileSync(path.join(dir, "attack_dos_loop.wasm"));
const wasmCfiBytes    = fs.readFileSync(path.join(dir, "attack_call_indirect.wasm"));
const wasmBadBytes    = fs.readFileSync(path.join(dir, "attack_malformed.wasm"));
const wasmV128Bytes   = fs.readFileSync(path.join(dir, "vec_simd_v128.wasm"));
const wasmVscaBytes   = fs.readFileSync(path.join(dir, "vec_scalar.wasm"));
const wasmVopsBytes   = fs.readFileSync(path.join(dir, "vec_v128_ops_test.wasm"));
const wasmF32Bytes    = fs.readFileSync(path.join(dir, "wasm_f32_dot.wasm"));
const tablesBytes     = fs.readFileSync(path.join(dir, "scene_tables.bin"));

for (const [name, bytes] of [
  ["render_3d", wasm3dBytes],
  ["attack_oob", wasmOobBytes],
  ["attack_wrap32", wasmWrap32Bytes],
  ["attack_dos_loop", wasmDosBytes],
  ["attack_call_indirect", wasmCfiBytes],
  ["vec_simd_v128", wasmV128Bytes],
  ["vec_scalar", wasmVscaBytes],
  ["vec_v128_ops_test", wasmVopsBytes],
  ["wasm_f32_dot", wasmF32Bytes],
]) {
  if (!WebAssembly.validate(bytes)) {
    console.error(`W3C WebAssembly.validate FAILED for ${name}!`);
    process.exit(1);
  }
}

// 1. Verify 3D renderer bit-exactness
const inst3d = new WebAssembly.Instance(new WebAssembly.Module(wasm3dBytes));
const mem = new Uint8Array(inst3d.exports.memory.buffer);
mem.set(tablesBytes, 0xA000);

function runCase(ay, ax, scene, style) {
  const px = inst3d.exports.render_frame(ay, ax, scene, style) >>> 0;
  const crc = crc32c(mem, 0x1000, 0xA000);
  return { px, crc };
}

const cube = runCase(24, 18, 0, 0);
const octa = runCase(40, 22, 1, 0);
const gem  = runCase(64, 28, 2, 0);
const wire = runCase(24, 18, 0, 1);

// 2. Verify OOB and Wrap32 trap in V8
let oobTrapped = false;
try { new WebAssembly.Instance(new WebAssembly.Module(wasmOobBytes)).exports.attack_oob(); } catch (e) { oobTrapped = true; }
let wrap32Trapped = false;
try { new WebAssembly.Instance(new WebAssembly.Module(wasmWrap32Bytes)).exports.attack_wrap32(); } catch (e) { wrap32Trapped = true; }
let cfiTrapped = false;
try { new WebAssembly.Instance(new WebAssembly.Module(wasmCfiBytes)).exports.attack_cfi(); } catch (e) { cfiTrapped = true; }
const badRejected = !WebAssembly.validate(wasmBadBytes);
if (!oobTrapped || !wrap32Trapped || !cfiTrapped || !badRejected) {
  console.error(`Expected traps/reject in V8: oob=${oobTrapped} wrap32=${wrap32Trapped} cfi=${cfiTrapped} bad=${badRejected}`);
  process.exit(1);
}

// 3. Verify v128 SIMD kernel vs scalar Wasm kernel (128 int32 elements x 32 rounds, bias=0x1357)
function initVecMem(inst) {
  const dv = new DataView(inst.exports.memory.buffer);
  for (let i = 0; i < 128; i++) {
    const a = ((i * 37) - 911) | 0;
    const b = ((i * 19) + 53) | 0;
    dv.setInt32(0xB000 + i * 4, a, true);
    dv.setInt32(0xB200 + i * 4, b, true);
    dv.setInt32(0xB400 + i * 4, 0, true);
  }
}

const instV128 = new WebAssembly.Instance(new WebAssembly.Module(wasmV128Bytes));
initVecMem(instV128);
const vecV128Sum = instV128.exports.vec_bench(32, 0x1357) >>> 0;
const vecV128Crc = crc32c(new Uint8Array(instV128.exports.memory.buffer), 0xB400, 0xB600);

const instVsca = new WebAssembly.Instance(new WebAssembly.Module(wasmVscaBytes));
initVecMem(instVsca);
const vecVscaSum = instVsca.exports.vec_bench(32, 0x1357) >>> 0;
const vecVscaCrc = crc32c(new Uint8Array(instVsca.exports.memory.buffer), 0xB400, 0xB600);

if (vecV128Sum !== vecVscaSum || vecV128Crc !== vecVscaCrc) {
  console.error(`v128 vs scalar mismatch: sum ${vecV128Sum} vs ${vecVscaSum}, crc ${vecV128Crc} vs ${vecVscaCrc}`);
  process.exit(1);
}

// 4. Verify v128 feature test (bitselect, swizzle, splat, replace_lane, min_s, max_s, gt_s, bitmask)
const instVops = new WebAssembly.Instance(new WebAssembly.Module(wasmVopsBytes));
initVecMem(instVops);
const vopsDigest = instVops.exports.vec_ops_test(1234) >>> 0;

// 5. Verify W3C Wasm f32 hardware FP32 dot-product + sqrt/div/minmax/select kernel
const instF32 = new WebAssembly.Instance(new WebAssembly.Module(wasmF32Bytes));
const f32DotBits = instF32.exports.f32_dot(16) >>> 0;

console.log(JSON.stringify({
  node_version: process.version,
  valid: true,
  cube_pixels: cube.px,
  cube_crc: cube.crc,
  octa_pixels: octa.px,
  octa_crc: octa.crc,
  gem_pixels: gem.px,
  gem_crc: gem.crc,
  wire_pixels: wire.px,
  wire_crc: wire.crc,
  vec_v128_sum: vecV128Sum,
  vec_v128_crc: vecV128Crc,
  vec_match: true,
  v128_ops_digest: vopsDigest,
  f32_dot_bits: f32DotBits,
  oob_trapped: oobTrapped,
  wrap32_trapped: wrap32Trapped
}));
