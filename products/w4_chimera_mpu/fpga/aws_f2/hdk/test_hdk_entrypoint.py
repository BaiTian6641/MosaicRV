#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Unit tests for the official AWS EC2 F2 HDK DCP build script, clock constraints,
Vivado 2024.2 TCL entrypoint, and manifest schema.

Verifies locally (zero Vivado installation required):
  1. `hdk/aws_build_dcp_from_cl.sh --dry-run` with official HDK script path passes
     `--cl cl_mosaicrv --clock_recipe_a A1` and NEVER passes `-c A1` / `--cl A1`.
  2. Explicit `--clock_recipe_a A0` and `--cl-profile W4_F2_BRINGUP` generate
     exact official flags and distinct `CL_PROFILE_ID=1` + `EXPECTED_CFG_HASH`.
  3. Negative controls: invalid `--clock_recipe_a Z9`, invalid `--cl-profile BOGUS`,
     invalid `--mode bogus`, and `--cl A1` ALL fail closed (non-zero).
  4. `hdk/cl_mosaicrv_clocks.xdc` strictly constrains `clk_main_a0` to 4.000 ns
     (250.0 MHz, Official AWS F2 Recipe A1) and NEVER 8.000 ns.
  5. `hdk/synth_cl_mosaicrv.tcl` enforces Vivado 2024.2, loads `cl_mosaicrv_clocks.xdc`
     and `cl_mosaicrv_ddr_arb.sv`, and emits hierarchical utilization, WNS/WHS,
     DRC, first-failure-stage capture, and routed DCP.
  6. `f2_hdk_manifest.json` records Official F2 Recipe A1 = 250.0 MHz (4.000 ns)
     and marks cloud Vivado / EC2 F2 board execution explicitly `NOT_RUN_LOCAL`.
"""

from __future__ import annotations

import json
import pathlib
import re
import subprocess
import sys
import tempfile

HDK_DIR = pathlib.Path(__file__).resolve().parent
AWS_F2_DIR = HDK_DIR.parent
BUILD_SH = HDK_DIR / "aws_build_dcp_from_cl.sh"
CLOCKS_XDC = HDK_DIR / "cl_mosaicrv_clocks.xdc"
PHYS_XDC = HDK_DIR / "cl_mosaicrv_f2_constraints.xdc"
SYNTH_TCL = HDK_DIR / "synth_cl_mosaicrv.tcl"
MANIFEST_JSON = AWS_F2_DIR / "f2_hdk_manifest.json"


def run_build_sh(args: list[str]) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["bash", str(BUILD_SH), *args],
        cwd=str(AWS_F2_DIR),
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )


def main() -> int:
    # 1. Default W4_STD_PROD + Official HDK simulated script path
    with tempfile.TemporaryDirectory(prefix="sim_hdk_") as tmp:
        fake_py = pathlib.Path(tmp) / "aws_build_dcp_from_cl.py"
        fake_py.write_text("#!/usr/bin/env python3\n", encoding="utf-8")

        p = run_build_sh(["--dry-run", "--simulate-hdk-py", str(fake_py)])
        assert p.returncode == 0, f"default dry-run failed: {p.stderr}\n{p.stdout}"
        cmd_lines = [ln for ln in p.stdout.splitlines() if ln.startswith("DRY_RUN_CMD:")]
        env_lines = [ln for ln in p.stdout.splitlines() if ln.startswith("DRY_RUN_ENV:")]
        assert len(cmd_lines) == 1 and len(env_lines) == 1, p.stdout
        cmd = cmd_lines[0]
        env = env_lines[0]

        assert "--cl cl_mosaicrv" in cmd, f"missing --cl cl_mosaicrv: {cmd}"
        assert "--clock_recipe_a A1" in cmd, f"missing --clock_recipe_a A1: {cmd}"
        assert "--mode small_shell" in cmd, f"missing --mode small_shell: {cmd}"
        assert "-c A1" not in cmd and "-c A0" not in cmd and "-c A2" not in cmd, f"BAD -c <recipe> flag: {cmd}"
        assert "--cl A1" not in cmd and "-cl A1" not in cmd, f"BAD --cl <recipe> flag: {cmd}"
        assert "CL_PROFILE=W4_STD_PROD" in env, env
        assert "CL_PROFILE_ID=0" in env, env
        assert "EXPECTED_CFG_HASH=0x75b80555d788dd1f" in env, env
        assert "CL_GIT_SHA=0x00000000" not in env, f"stale/zero GIT_SHA: {env}"
        assert "62cb4357" not in env.lower(), f"stale 62cb4357 GIT_SHA: {env}"

        # 2. Recipe A0 + xdma_shell + --aws_clk_gen + W4_F2_BRINGUP
        p2 = run_build_sh(
            [
                "--dry-run",
                "--simulate-hdk-py",
                str(fake_py),
                "--cl-profile",
                "W4_F2_BRINGUP",
                "--clock_recipe_a",
                "A0",
                "--mode",
                "xdma_shell",
                "--aws_clk_gen",
            ]
        )
        assert p2.returncode == 0, f"bringup dry-run failed: {p2.stderr}\n{p2.stdout}"
        cmd2 = [ln for ln in p2.stdout.splitlines() if ln.startswith("DRY_RUN_CMD:")][0]
        env2 = [ln for ln in p2.stdout.splitlines() if ln.startswith("DRY_RUN_ENV:")][0]
        assert "--cl cl_mosaicrv" in cmd2, cmd2
        assert "--clock_recipe_a A0" in cmd2, cmd2
        assert "--mode xdma_shell" in cmd2, cmd2
        assert "--aws_clk_gen" in cmd2, cmd2
        assert "CL_PROFILE=W4_F2_BRINGUP" in env2, env2
        assert "CL_PROFILE_ID=1" in env2, env2
        assert "EXPECTED_CFG_HASH=0x75b80555d788dd1f" not in env2, (
            f"W4_F2_BRINGUP must NOT reuse W4_STD_PROD hash: {env2}"
        )

    # 3. Standalone Vivado mode dry-run
    p3 = run_build_sh(["--dry-run"])
    assert p3.returncode == 0, p3.stderr
    assert "synth_cl_mosaicrv.tcl" in p3.stdout, p3.stdout

    # 4. Negative controls: bad clock recipe, bad profile, bad mode, clock passed to --cl
    for bad_args in [
        ["--dry-run", "--clock_recipe_a", "Z9"],
        ["--dry-run", "--cl-profile", "BOGUS"],
        ["--dry-run", "--mode", "bad_shell"],
        ["--dry-run", "--cl", "A1"],
    ]:
        pb = run_build_sh(bad_args)
        assert pb.returncode != 0, f"negative control {bad_args} unexpectedly succeeded!"

    # 5. Clock XDC strictly matches official AWS F2 Recipe A1 = 250.0 MHz / 4.000 ns
    clk_text = CLOCKS_XDC.read_text(encoding="utf-8")
    assert "clk_main_a0_period_ns  4.000" in clk_text, "clk_main_a0 must be 4.000 ns (250 MHz)"
    assert re.search(r"create_clock\s+-name\s+clk_main_a0\s+-period\s+\$clk_main_a0_period_ns", clk_text), (
        "missing parameterized create_clock clk_main_a0"
    )
    phys_text = PHYS_XDC.read_text(encoding="utf-8")
    assert "create_clock" not in phys_text, "physical XDC must not duplicate/override clk_main_a0!"

    # 6. Vivado TCL checks
    tcl_text = SYNTH_TCL.read_text(encoding="utf-8")
    for needle in [
        'set expected_vivado "2024.2"',
        "cl_mosaicrv_ddr_arb.sv",
        "cl_mosaicrv_clocks.xdc",
        "cl_mosaicrv_f2_constraints.xdc",
        "report_utilization -hierarchical",
        "report_timing_summary",
        "report_drc",
        "first_failed_stage",
        ".routed.dcp",
    ]:
        assert needle in tcl_text, f"synth_cl_mosaicrv.tcl missing '{needle}'"

    # 7. Manifest JSON checks
    m = json.loads(MANIFEST_JSON.read_text(encoding="utf-8"))
    assert m["toolchain_lock"]["vivado_version_lock"] == "2024.2"
    assert m["toolchain_lock"]["clk_main_a0_mhz"] == 250.0
    assert m["toolchain_lock"]["clk_main_a0_period_ns"] == 4.0
    assert m["verification_status"]["vivado_dcp_and_afi_build"] == "NOT_RUN_LOCAL"
    assert m["verification_status"]["real_ec2_f2_board_run"] == "NOT_RUN_LOCAL"

    print("PASS: ALL AWS F2 HDK build script, 250 MHz Recipe A1 XDC, Vivado TCL, and negative-control checks passed!")
    return 0


if __name__ == "__main__":
    sys.exit(main())
