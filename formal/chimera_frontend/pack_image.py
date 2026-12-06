# SPDX-License-Identifier: Apache-2.0
"""Extract the *hardware* image used by the repository's standard-Wasm benches.
Print deterministic SV for SBY's inline file facility; never write the checkout.
"""
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tools/chimera"))
from emit_wasm_std_chimera_header import lower_pack_with_std_fixes


def generate():
    hw = lower_pack_with_std_fixes()
    rows = dict((op, meta) for op, meta, _, _ in hw["lut_entries"])
    fd_row, = (row for row in hw["cam_entries"] if row[1:3] == (65535, 0x0cfd))
    fd_index, *fd_words = fd_row
    yield f"localparam [4:0] FD_ROW = 5'd{fd_index};"
    yield f"localparam [63:0] LUT_CTRL = 64'h{hw['lut_ctrl_word']:016x};"
    for i, word in enumerate(fd_words):
        yield f"localparam [63:0] FD_SW{i} = 64'h{word:016x};"

    def rom(name, values):
        yield f"function automatic [63:0] {name}(input [7:0] index);"
        yield "    case (index)"
        for index, value in sorted(values.items()):
            yield f"        8'd{index}: {name} = 64'h{value:016x};"
        yield f"        default: {name} = 0;"
        yield "    endcase"
        yield "endfunction"

    yield from rom("lut_meta", rows)
    yield from rom("prog_word", dict(enumerate(hw["parsevm_prog"])))


if __name__ == "__main__":
    print("\n".join(generate()))
