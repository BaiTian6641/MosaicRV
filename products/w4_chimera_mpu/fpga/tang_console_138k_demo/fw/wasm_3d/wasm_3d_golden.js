#!/usr/bin/env node
// SPDX-License-Identifier: Apache-2.0
// Node.js V8 Bit-Exact Reference Oracle for Tang Console 138K W3C 3D WebAssembly.
// Validates render_3d.wasm + attack_oob.wasm + attack_dos_loop.wasm via
// WebAssembly.validate(), executes render_3d.wasm on V8, and prints golden
// pixel counts + Castagnoli CRC-32C checksums over the 128x144 3D viewport.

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
const wasm3dBytes  = fs.readFileSync(path.join(dir, "render_3d.wasm"));
const wasmOobBytes = fs.readFileSync(path.join(dir, "attack_oob.wasm"));
const wasmDosBytes = fs.readFileSync(path.join(dir, "attack_dos_loop.wasm"));
const tablesBytes  = fs.readFileSync(path.join(dir, "scene_tables.bin"));

const valid3d  = WebAssembly.validate(wasm3dBytes);
const validOob = WebAssembly.validate(wasmOobBytes);
const validDos = WebAssembly.validate(wasmDosBytes);
if (!valid3d || !validOob || !validDos) {
  console.error(`W3C validation failed: 3d=${valid3d} oob=${validOob} dos=${validDos}`);
  process.exit(1);
}

const mod3d = new WebAssembly.Module(wasm3dBytes);
const inst3d = new WebAssembly.Instance(mod3d);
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

if (cube.px < 500 || octa.px < 500 || gem.px < 500 || wire.px < 200) {
  console.error(`Unexpectedly low rendered pixels: cube=${cube.px} octa=${octa.px} gem=${gem.px} wire=${wire.px}`);
  process.exit(1);
}

// Verify attack_oob.wasm actually traps in V8 too!
const modOob = new WebAssembly.Module(wasmOobBytes);
const instOob = new WebAssembly.Instance(modOob);
let oobTrapped = false;
try {
  instOob.exports.attack_oob();
} catch (e) {
  oobTrapped = true;
}
if (!oobTrapped) {
  console.error("Expected attack_oob.wasm to trap OOB in V8!");
  process.exit(1);
}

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
  oob_trapped: oobTrapped
}));
