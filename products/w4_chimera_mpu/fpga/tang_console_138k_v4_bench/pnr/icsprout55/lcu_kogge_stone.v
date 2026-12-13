// SPDX-License-Identifier: Apache-2.0
// Kogge-Stone O(log2 W) Parallel-Prefix Lookahead Carry Unit (`$lcu`) Techmap
// for Yosys `alumacc` + `techmap` (matches OpenROAD-flow-scripts `lcu_kogge_stone.v`).
// Replaces O(W) ripple-carry chains on $add/$sub/$lt/$le/$gt/$ge/$alu/$macc with
// logarithmic parallel-prefix carry trees. Strictly ISA-agnostic (R01 == 0).

(* techmap_celltype = "$lcu" *)
module _80_lcu_kogge_stone (P, G, CI, CO);
	parameter WIDTH = 2;

	(* force_downto *)
	input [WIDTH-1:0] P, G;
	input CI;

	(* force_downto *)
	output [WIDTH-1:0] CO;

	integer i, j;
	(* force_downto *)
	reg [WIDTH-1:0] p, g;

	wire [1023:0] _TECHMAP_DO_ = "proc; opt -fast";

	always @* begin
		p = P;
		g = G;

		g[0] = g[0] | (p[0] & CI);

		for (i = 0; i < $clog2(WIDTH); i = i + 1) begin
			for (j = WIDTH - 1; j >= 2**i; j = j - 1) begin
				g[j] = g[j] | p[j] & g[j - 2**i];
				p[j] = p[j] & p[j - 2**i];
			end
		end
	end

	assign CO = g;
endmodule
