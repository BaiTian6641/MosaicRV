#!/usr/bin/env python3
"""Build a strict NEMU reference artifact (nemu_p0_strict_v004) in isolation.

    python3 tools/build_nemu_reference.py
    python3 tools/build_nemu_reference.py --guest mosaic-x86 \
        --out results/reference/nemu_p0_strict --build-jobs 6

What this does, and refuses to do:

  * Locates the already-present pinned NEMU Git repository inside the x86_64
    Lima guest (mosaic-ref/NEMU-f39e) and verifies HEAD == f39e3077 before
    anything else. Baseline source/config/binary stay unchanged; only Git
    worktree metadata is added. A NEW detached worktree materializes the pin's
    cached objects without cloning unrelated promisor history or downloading
    missing objects; no archive or fabricated version string.
  * Reuses the already-present, licensed third-party dependency resources
    (berkeley-softfloat-3, LibCheckpointAlpha gcpt_restore, nanopb,
    LibCheckpoint) by copying them out of the baseline tree into the isolated
    tree AFTER checking the exact availability paths the upstream scripts
    bind on (scripts/softfloat.mk, LibcheckpointAlpha.mk, nanopb.mk,
    Libcheckpoint.mk guard their auto-``git clone`` on these very paths).
    A missing resource is a hard refusal: the upstream auto-download path is
    never triggered, nothing is ever fetched from the network.
  * Reads and retains the baseline ``.config`` and changes exactly one
    supported alignment choice: CONFIG_AC_SOFT=y with CONFIG_AC_NONE and
    CONFIG_AC_HOST unset. The modified config is then normalized by the
    upstream kconfig tooling (``conf --syncconfig`` built in-tree), and the
    final enabled-symbol set must differ from the baseline by that one choice
    and nothing else, or the build record records a refusal.
  * Runs the real upstream build (``make SHARE=1``) with bounded jobs. The
    upstream ``compile_git`` tracer side effect is disabled through a
    supported make command-line variable override (``git_commit=true``)
    -- no source patch -- so the isolated repo HEAD stays pinned throughout;
    this is re-verified after the build.
  * Preserves the baseline ``.so``: its byte hash is taken before and after
    and must be identical. The new artifact hash and size are recorded from
    the actual file. No artifact is ever fabricated; every missing resource
    or failing command exits nonzero with logs retained.

This builder does NOT run or claim the Difftest ABI check. After a
successful build it records ``abi_verdict: not_run_by_builder`` and prints
the exact command for the parent-owned verifier
(tools/check_nemu_abi.py) to execute.

Exit status: 0 build record complete, nonzero on any refusal/failure.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)

EXPECTED_COMMIT = "f39e3077d7bac3cd9a3a853a9300a5f8f0293a2c"
BASELINE_SHA256 = "7418e2eacffdc2729a855e2feaf860fe417d63d6f2c579dda8e141498f26eb42"
REF_SOURCE = "nemu_p0_strict_v004"
DEFAULT_GUEST = "mosaic-x86"
DEFAULT_GUEST_NEMU = "mosaic-ref/NEMU-f39e"
DEFAULT_GUEST_SRC = "mosaic-ref-build/nemu_p0_strict_v004-worktree"
BASELINE_SO_REL = "build/riscv64-nemu-interpreter-so"

# Upstream scripts bind their dependency reuse on exactly these paths
# (guard expressions in scripts/softfloat.mk, scripts/LibcheckpointAlpha.mk,
# scripts/nanopb.mk, scripts/Libcheckpoint.mk). If these exist in the
# isolated tree, the guarded auto-clone branches can never fire.
DEPENDENCIES = [
    # (availability probe + binding file under the baseline tree,
    #  directory to copy relative to the baseline tree,
    #  destination parent directory relative to the isolated tree)
    ("resource/softfloat/repo/COPYING.txt", "resource/softfloat/repo",
     "resource/softfloat"),
    ("resource/gcpt_restore/src/restore_rom_addr.h", "resource/gcpt_restore",
     "resource"),
    ("resource/nanopb/LICENSE.txt", "resource/nanopb", "resource"),
    ("resource/LibCheckpoint/configure", "resource/LibCheckpoint",
     "resource"),
]

AC_SOFT_SET = "CONFIG_AC_SOFT=y"
AC_NONE_SET = "CONFIG_AC_NONE=y"


class Refusal(Exception):
    """Any condition that must abort with a nonzero exit and retained logs."""


def sh(cmd, **kw):
    try:
        proc = subprocess.run(cmd, stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT, timeout=60, **kw)
    except (OSError, subprocess.SubprocessError) as exc:
        raise Refusal("cannot run %s: %s" % (" ".join(cmd), exc))
    return proc.returncode, proc.stdout.decode("utf-8", "replace")


class Builder:
    def __init__(self, guest, guest_nemu, guest_src, out_dir, jobs):
        self.guest = guest
        self.guest_nemu = guest_nemu
        self.guest_src = guest_src
        self.out_dir = out_dir
        self.jobs = jobs
        self.logs_dir = os.path.join(out_dir, "logs")
        self.steps = []          # ordered command/exit/log records
        self.counters = {"step": 0}

        if shutil.which("limactl") is None:
            raise Refusal("limactl is not installed; no x86_64 guest reachable")

        os.makedirs(self.logs_dir, exist_ok=True)
        guest_cwd = self.guest_text("guest_workdir", "pwd")
        self.guest_nemu = os.path.normpath(
            guest_nemu if os.path.isabs(guest_nemu) else guest_cwd + "/" + guest_nemu)
        self.guest_src = os.path.normpath(
            guest_src if os.path.isabs(guest_src) else guest_cwd + "/" + guest_src)

    # -- guest command plumbing ------------------------------------------------
    def guest_run(self, name, script, timeout=60, stdin_text=None):
        """Run one shell script inside the guest; capture output to a log."""
        self.counters["step"] += 1
        step_id = "%02d_%s" % (self.counters["step"], name)
        log_path = os.path.join(self.logs_dir, step_id + ".log")
        cmd = ["limactl", "shell", self.guest, "--", "bash", "-lc",
               "export GIT_ALLOW_PROTOCOL=file; " + script]
        try:
            proc = subprocess.run(cmd, input=stdin_text.encode("utf-8") if stdin_text is not None else None,
                                  stdout=subprocess.PIPE,
                                  stderr=subprocess.STDOUT, timeout=timeout)
            out = proc.stdout.decode("utf-8", "replace")
            code = proc.returncode
        except (OSError, subprocess.SubprocessError) as exc:
            out = "host-side failure running guest command: %r\n" % (exc,)
            code = -1
        with open(log_path, "w", encoding="utf-8") as fh:
            fh.write("$ %s\n\n%s" % (script, out))
        record = {"step": step_id, "command": script, "exit": code,
                  "log": os.path.relpath(log_path, self.out_dir)}
        self.steps.append(record)
        return code, out

    def guest_must(self, name, script, timeout=60, stdin_text=None):
        code, out = self.guest_run(name, script, timeout, stdin_text)
        if code != 0:
            raise Refusal("guest step %r failed (exit %s); log retained"
                          % (name, code))
        return out

    def guest_text(self, name, script):
        return self.guest_must(name, script).strip()

    # -- record ---------------------------------------------------------------
    def write_record(self, extra):
        record = {
            "builder": "tools/build_nemu_reference.py",
            "ref_source": REF_SOURCE,
            "expected_commit": EXPECTED_COMMIT,
            "guest": self.guest,
            "paths": {
                "baseline_nemu_home_guest": self.guest_nemu,
                "isolated_src_dir_guest": self.guest_src,
                "new_artifact_guest": self.guest_src + "/" + BASELINE_SO_REL,
                "baseline_artifact_guest": self.guest_nemu + "/" + BASELINE_SO_REL,
                "out_dir": os.path.relpath(self.out_dir, REPO),
                "logs_dir": "logs",
            },
            "steps": self.steps,
        }
        record.update(extra)
        path = os.path.join(self.out_dir, "build_record.json")
        with open(path, "w", encoding="utf-8") as fh:
            json.dump(record, fh, indent=2, sort_keys=True)
            fh.write("\n")
        return path

    # -- helpers ---------------------------------------------------------------
    def sha256(self, label, guest_path):
        out = self.guest_text("hash_" + label,
                              "sha256sum %s" % shquote(guest_path))
        match = re.match(r"^([0-9a-f]{64})\s", out)
        if not match:
            raise Refusal("cannot hash %s: %r" % (guest_path, out[:200]))
        return match.group(1)

    # -- pipeline ---------------------------------------------------------------
    def run(self):
        # 0. fresh isolated directory: refuse to reuse or destroy anything
        code, out = self.guest_run("preflight_src_dir",
                                   "test ! -e %s && echo absent"
                                   % shquote(self.guest_src))
        if code != 0 or out.strip() != "absent":
            raise Refusal("isolated source dir %r already exists on guest; "
                          "refusing to reuse or destroy it" % self.guest_src)

        # 1. baseline identity: real git repo pinned at the exact commit
        head = self.guest_text(
            "baseline_head",
            "git -C %s rev-parse HEAD" % shquote(self.guest_nemu))
        if head != EXPECTED_COMMIT:
            raise Refusal("baseline HEAD is %s, expected %s"
                          % (head, EXPECTED_COMMIT))
        baseline_dirty = self.guest_text(
            "baseline_status",
            "git -C %s status --porcelain | wc -l" % shquote(self.guest_nemu))

        # 2. baseline artifact hash BEFORE
        baseline_so_before = self.sha256("baseline_before",
                                         self.guest_nemu + "/" + BASELINE_SO_REL)
        if baseline_so_before != BASELINE_SHA256:
            raise Refusal("baseline artifact is not the approved pinned .so")

        # 3. Checkout only this cached pin. A local clone of a partial repository
        # tries to package missing historical objects; a detached worktree does not.
        destination = shquote(self.guest_src) if os.path.isabs(self.guest_src) \
            else '"$PWD"/' + shquote(self.guest_src)
        self.guest_must(
            "create_worktree",
            "git -C %s worktree add --quiet --detach %s %s"
            % (shquote(self.guest_nemu), destination, EXPECTED_COMMIT))
        iso_head = self.guest_text(
            "verify_iso_head",
            "git -C %s rev-parse HEAD" % shquote(self.guest_src))
        if iso_head != EXPECTED_COMMIT:
            raise Refusal("isolated HEAD is %s, expected %s"
                          % (iso_head, EXPECTED_COMMIT))

        # 4. dependency resources: check binding, refuse if missing, copy out
        for probe, _, _ in DEPENDENCIES:
            code, out = self.guest_run(
                "dep_probe",
                "test -f %s && echo present"
                % shquote("%s/%s" % (self.guest_nemu, probe)))
            if code != 0 or out.strip() != "present":
                raise Refusal(
                    "dependency resource missing on guest: %s (upstream binds "
                    "auto-download on this path; refusing instead of fetching)"
                    % probe)
        mkdirs = " ".join(shquote(self.guest_src + "/" + dest)
                          for _, _, dest in DEPENDENCIES)
        self.guest_must("dep_mkdirs", "mkdir -p %s" % mkdirs)
        for probe, src_rel, dest_rel in DEPENDENCIES:
            self.guest_must(
                "dep_copy",
                "cp -a %s %s"
                % (shquote("%s/%s" % (self.guest_nemu, src_rel)),
                   shquote("%s/%s" % (self.guest_src, dest_rel))),
                timeout=600)
        for probe, _, _ in DEPENDENCIES:
            code, out = self.guest_run(
                "dep_bind_check",
                "test -f %s && echo bound"
                % shquote("%s/%s" % (self.guest_src, probe)))
            if code != 0 or out.strip() != "bound":
                raise Refusal("dependency did not bind in isolated tree: %s"
                              % probe)

        # 5. baseline .config: read, retain, apply the one supported change
        baseline_config_text = self.guest_must(
            "read_baseline_config",
            "cat %s/.config" % shquote(self.guest_nemu))
        modified_config, config_delta = apply_ac_choice(baseline_config_text)
        with open(os.path.join(self.out_dir, "baseline.config"), "w",
                  encoding="utf-8") as fh:
            fh.write(baseline_config_text)
        with open(os.path.join(self.out_dir, "modified_prenormal.config"), "w",
                  encoding="utf-8") as fh:
            fh.write(modified_config)
        self.guest_must("write_iso_config", "cat > %s/.config"
                        % shquote(self.guest_src),
                        stdin_text=modified_config)

        # 6. upstream config normalization via in-tree kconfig tooling
        self.guest_must(
            "build_kconfig_conf",
            "make -s -j%d -C %s/tools/kconfig NAME=conf NEMU_HOME=%s"
            % (self.jobs, shquote(self.guest_src), shquote(self.guest_src)),
            timeout=600)
        self.guest_must(
            "build_fixdep",
            "make -s -j%d -C %s/tools/fixdep NEMU_HOME=%s"
            % (self.jobs, shquote(self.guest_src), shquote(self.guest_src)),
            timeout=600)
        self.guest_must(
            "syncconfig",
            "cd %s && tools/kconfig/build/conf --syncconfig Kconfig"
            % shquote(self.guest_src), timeout=600)

        # 7. the final config delta must stay within the supported choice
        final_config = self.guest_must(
            "read_final_config", "cat %s/.config" % shquote(self.guest_src))
        with open(os.path.join(self.out_dir, "final.config"), "w",
                  encoding="utf-8") as fh:
            fh.write(final_config)
        observed_delta = check_config_delta(baseline_config_text,
                                            final_config)

        # provenance hashes of the config inputs
        config_hashes = {
            "baseline_config": self.sha256("baseline_config",
                                           self.guest_nemu + "/.config"),
            "final_config": self.sha256("final_config",
                                        self.guest_src + "/.config"),
            "Kconfig": self.sha256("Kconfig", self.guest_src + "/Kconfig"),
            "mmu_c": self.sha256("mmu_c",
                                 self.guest_src + "/src/isa/riscv64/system/mmu.c"),
        }

        # 8. real upstream build with bounded jobs; compile_git disabled via
        #    supported command-line override (no source patch)
        build_script = ("make -C %s -j%d SHARE=1 git_commit=true NEMU_HOME=%s"
                        % (shquote(self.guest_src), self.jobs,
                           shquote(self.guest_src)))
        code, out = self.guest_run("build", build_script, timeout=3600)
        build_exit = code
        if build_exit != 0:
            raise Refusal("upstream build failed (exit %s); logs retained"
                          % build_exit)

        # 9. post-build verification
        iso_head_after = self.guest_text(
            "verify_iso_head_after",
            "git -C %s rev-parse HEAD" % shquote(self.guest_src))
        if iso_head_after != EXPECTED_COMMIT:
            raise Refusal("isolated HEAD moved during build: %s"
                          % iso_head_after)
        baseline_so_after = self.sha256("baseline_after",
                                        self.guest_nemu + "/" + BASELINE_SO_REL)
        if baseline_so_after != baseline_so_before:
            raise Refusal("baseline .so changed during build (%s -> %s)"
                          % (baseline_so_before, baseline_so_after))

        new_so = self.guest_src + "/" + BASELINE_SO_REL
        code, out = self.guest_run("new_artifact_probe",
                                   "test -f %s && echo present"
                                   % shquote(new_so))
        if code != 0 or out.strip() != "present":
            raise Refusal("build reported success but %s is absent" % new_so)
        new_so_hash = self.sha256("new_artifact", new_so)
        if new_so_hash == baseline_so_before:
            raise Refusal("alignment-config artifact is byte-identical to baseline")
        new_so_size = int(self.guest_text(
            "new_artifact_size", "stat -c %%s %s" % shquote(new_so)))
        new_so_symbols = self.guest_text(
            "new_artifact_symbols",
            "nm -D --defined-only %s | grep -c ' difftest_'"
            % shquote(new_so))

        # 10. record + hand the ABI check to the parent-owned verifier
        abi_command = ("python3 tools/check_nemu_abi.py --guest %s "
                       "--nemu-home %s --out %s/abi"
                       % (self.guest, self.guest_src,
                          os.path.relpath(self.out_dir, REPO)))
        record_path = self.write_record({
            "source_commit": iso_head_after,
            "baseline_working_tree_dirty_entries": int(baseline_dirty),
            "baseline_so_sha256_before": baseline_so_before,
            "baseline_so_sha256_after": baseline_so_after,
            "baseline_untouched": baseline_so_after == baseline_so_before,
            "new_artifact": {
                "path_guest": new_so,
                "sha256": new_so_hash,
                "size_bytes": new_so_size,
                "differs_from_baseline": new_so_hash != baseline_so_before,
                "exported_difftest_symbols": int(new_so_symbols),
            },
            "config": {
                "choice": "AC_SOFT=y with AC_NONE/AC_HOST unset",
                "delta": config_delta,
                "observed_delta": observed_delta,
                "normalization": "tools/kconfig/build/conf --syncconfig Kconfig",
                "hashes": config_hashes,
            },
            "dependencies": {
                src_rel: {"binding": probe, "copied_to": dest_rel + "/" +
                          src_rel.rsplit("/", 1)[-1]}
                for probe, src_rel, dest_rel in DEPENDENCIES
            },
            "build": {
                "command": build_script,
                "exit": build_exit,
                "jobs": self.jobs,
                "compile_git_control": "git_commit=true (make command-line "
                                       "override; no source patch)",
            },
            "abi_verdict": "not_run_by_builder",
            "abi_command_for_parent": abi_command,
        })
        print("build record: %s" % record_path)
        print("new artifact : %s (sha256 %s)" % (new_so, new_so_hash))
        print("ABI check is owned by the parent agent; run exactly:")
        print("  " + abi_command)


def shquote(text):
    return "'" + text.replace("'", "'\\''") + "'"


def apply_ac_choice(text):
    """Rewrite exactly the supported alignment choice in the baseline config."""
    saw_soft_off = saw_none_on = False
    lines = []
    for line in text.splitlines():
        if line.strip() == "# CONFIG_AC_SOFT is not set":
            lines.append(AC_SOFT_SET)
            saw_soft_off = True
        elif line.strip() == AC_NONE_SET:
            lines.append("# CONFIG_AC_NONE is not set")
            saw_none_on = True
        else:
            lines.append(line)
    if not saw_soft_off or not saw_none_on:
        raise Refusal("baseline .config does not have the expected AC state "
                      "(AC_SOFT unset, AC_NONE set); refusing to guess")
    for line in lines:
        if line.startswith("CONFIG_AC_HOST"):
            raise Refusal("baseline .config sets CONFIG_AC_HOST; the strict "
                          "profile requires it unset")
    delta = {
        "set": {"CONFIG_AC_SOFT": "y"},
        "unset": {"CONFIG_AC_NONE": "y"},
    }
    return "\n".join(lines) + "\n", delta


def config_assignment_map(text):
    values = {}
    enabled = set()
    for line in text.splitlines():
        match = re.match(r"^(CONFIG_[A-Za-z0-9_]+)=(.*)$", line.strip())
        if match:
            values[match.group(1)] = match.group(2)
            continue
        match = re.match(r"^# (CONFIG_[A-Za-z0-9_]+) is not set$", line.strip())
        if match:
            values[match.group(1)] = "n"
    for key, val in values.items():
        if val in ("y", "m"):
            enabled.add(key)
    return values, enabled


def check_config_delta(baseline_text, final_text):
    base_values, base_enabled = config_assignment_map(baseline_text)
    final_values, final_enabled = config_assignment_map(final_text)
    problems = []
    if final_enabled - base_enabled != {"CONFIG_AC_SOFT"}:
        problems.append("newly enabled: %s"
                        % sorted(final_enabled - base_enabled))
    if base_enabled - final_enabled != {"CONFIG_AC_NONE"}:
        problems.append("newly disabled: %s"
                        % sorted(base_enabled - final_enabled))
    if final_values.get("CONFIG_AC_HOST") in ("y", "m"):
        problems.append("CONFIG_AC_HOST must stay unset")
    for key in set(base_values) | set(final_values):
        if key in ("CONFIG_AC_SOFT", "CONFIG_AC_NONE", "CONFIG_AC_HOST"):
            continue
        if base_values.get(key) != final_values.get(key):
            problems.append("%s changed %r -> %r"
                            % (key, base_values.get(key), final_values.get(key)))
    observed = {
        "enabled": sorted(final_enabled - base_enabled),
        "disabled": sorted(base_enabled - final_enabled),
    }
    if problems:
        raise Refusal("normalized config escaped the supported alignment "
                      "choice: " + "; ".join(problems))
    return observed


def main():
    parser = argparse.ArgumentParser(
        description="Build the strict pinned-source NEMU reference artifact "
                    "in an isolated guest directory (nemu_p0_strict_v004).")
    parser.add_argument("--guest", default=DEFAULT_GUEST,
                        help="Lima guest holding the pinned NEMU Git repo")
    parser.add_argument("--guest-nemu", default=DEFAULT_GUEST_NEMU,
                        help="baseline NEMU repo path inside the guest "
                             "(read-only to this builder)")
    parser.add_argument("--guest-src", default=DEFAULT_GUEST_SRC,
                        help="NEW isolated source/build directory inside the "
                             "guest; must not already exist")
    parser.add_argument("--out", default="results/reference/nemu_p0_strict",
                        help="host output directory for the build record")
    parser.add_argument("--build-jobs", type=int, default=6,
                        help="bounded parallel build jobs")
    args = parser.parse_args()

    out_dir = os.path.join(REPO, args.out) if not os.path.isabs(args.out) \
        else args.out
    os.makedirs(out_dir, exist_ok=True)

    builder = None
    try:
        builder = Builder(args.guest, args.guest_nemu, args.guest_src,
                          out_dir, max(1, args.build_jobs))
        builder.run()
    except Refusal as exc:
        # keep every log and the failure in the record; never fabricate
        print("REFUSED: %s" % exc, file=sys.stderr)
        if builder is not None:
            builder.write_record({"verdict": "FAIL", "failure": str(exc),
                                  "abi_verdict": "not_run_by_builder"})
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
