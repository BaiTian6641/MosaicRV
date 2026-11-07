#!/usr/bin/env python3
"""Throwaway I-087 negative sweep (rev 2, post parent-review repair).

Every mutation must be rejected, for the named reason. Run from the repo root:

    python3 /tmp/i087_negative.py

Exit 0 = every control rejected for the right reason. This is a throwaway
proof tool, not a repo test; the parent owns acceptance verification.
"""
import json, os, shutil, subprocess, sys, tempfile

REPO = "/Users/flare/MosaicRV"
sys.path.insert(0, os.path.join(REPO, "tools"))
from mosaic import config_check  # noqa: E402

IMPL = ["I-088", "I-089", "I-090"]
VER = ["V-081", "V-082", "V-083", "V-084", "I-091"]
DELETE = object()
PROTECTIONS = ["ecc", "crc", "independent-monitor", "address-transaction-binding"]

def sandbox():
    work = tempfile.mkdtemp(prefix="i087-neg-")
    root = os.path.join(work, "config")
    shutil.copytree(os.path.join(REPO, "config"), root)
    return work, root

def patch(root, path, edit):
    p = os.path.join(root, path)
    doc = json.load(open(p))
    edit(doc)
    json.dump(doc, open(p, "w"), indent=1)

def fake_delivery(root):
    patch(root, "status/implementation_status.json",
          lambda d: d["delivered_tasks"].extend(
              t for t in IMPL + VER if t not in d["delivered_tasks"]))

def enable(root, profile="p0", mode="dcls-lockstep", **over):
    """Flip the mode and build a self-consistent declaration; observation
    points are taken from the manifest's own replicable classification, which
    the validator holds to the actual-instantiated-state requirement."""
    def edit(d):
        decl = d["profiles"][profile]
        decl["mode"] = mode
        decl["shadow_delay_cycles"] = over.pop("delay", 2)
        decl["replicated_state"] = over.pop("replicated", decl["replicable_on_enable"])
        decl["observation_points"] = over.pop(
            "points", [i["point"] for i in decl["replicable_on_enable"]])
        decl["protected_harts"] = over.pop("harts", ["hart0"])
        decl["protected_resources"] = over.pop("resources", ["replica-pair-hart0"])
        decl["policies"] = over.pop("policies", {
            "debug": "pair-teardown-debug-withdrawn",
            "reset": "joint-replica-reset-delay-drain",
            "reconfiguration": "quiescent-boundary-pair-atomic",
            "fault_action": "fail_closed"})
        for k, v in over.items():
            if v is DELETE:
                del decl[k]
            else:
                decl[k] = v
    patch(root, "safety/lockstep.json", edit)

def fully_enable(root, profile="p0", **over):
    def protect(d):
        for i, domain in enumerate(d["profiles"][profile]["shared_domains"]):
            domain["protection"] = PROTECTIONS[i % len(PROTECTIONS)]
            domain["residual_risk"] = None
    enable(root, profile=profile, **over)
    patch(root, "safety/lockstep.json", protect)
    fake_delivery(root)

failures = []
def case(name, expect, build, profile="p0"):
    work, root = sandbox()
    try:
        build(root)
        b = config_check.load(profile, config_root=root)
        blob = "\n".join("%s: %s" % (p.where, p.message) for p in b.problems)
        if b.ok:
            failures.append(name); print("NOT REJECTED :", name)
        elif expect not in blob:
            failures.append(name); print("WRONG REASON :", name, "(no problem names %r)" % expect)
            for line in blob.splitlines(): print("     ", line)
        else:
            print("rejected     : %-46s -> %s" % (name, blob.splitlines()[0][:104]))
    finally:
        shutil.rmtree(work, ignore_errors=True)

def drop_point(section, point, profile="p0"):
    def build(root):
        patch(root, "safety/lockstep.json",
              lambda d: d["profiles"][profile].__setitem__(
                  section,
                  [i for i in d["profiles"][profile][section] if i["point"] != point]))
    return build

# -- schema level -----------------------------------------------------------
case("unsupported mode name", "not in enum",
     lambda r: patch(r, "safety/lockstep.json",
                     lambda d: d["profiles"]["p0"].__setitem__("mode", "lockstep")))
case("tmr voting advertisement", "must equal False",
     lambda r: patch(r, "safety/lockstep.json",
                     lambda d: d["mode_definitions"]["tmr-lockstep"]["voting"].__setitem__("supported", True)))
case("tmr recovery advertisement", "must equal False",
     lambda r: patch(r, "safety/lockstep.json",
                     lambda d: d["mode_definitions"]["tmr-lockstep"]["recovery"].__setitem__("supported", True)))
case("automatic correction claim", "must equal False",
     lambda r: patch(r, "safety/lockstep.json", lambda d: d.__setitem__("automatic_correction", True)))
case("safety certification claim", "must equal False",
     lambda r: patch(r, "safety/lockstep.json",
                     lambda d: d["safety_certification"].__setitem__("claimed", True)))
case("missing classification section", "missing required property",
     lambda r: patch(r, "safety/lockstep.json",
                     lambda d: d["profiles"]["p0"].pop("noncomparable_state")))
case("unknown observation point", "not in enum",
     lambda r: patch(r, "safety/lockstep.json",
                     lambda d: d["profiles"]["p0"]["observation_points"].append("mismatch-ledger")))
case("profile key outside p0..p3", "not in enum",
     lambda r: patch(r, "safety/lockstep.json",
                     lambda d: d["profiles"].__setitem__("p9", json.loads(json.dumps(d["profiles"]["p0"])))))

# -- none-mode consistency --------------------------------------------------
case("none declares observation points", "no comparator",
     lambda r: patch(r, "safety/lockstep.json",
                     lambda d: d["profiles"]["p0"]["observation_points"].append("pc-control-flow")))
case("none declares shadow delay", "no shadow",
     lambda r: patch(r, "safety/lockstep.json",
                     lambda d: d["profiles"]["p0"].__setitem__("shadow_delay_cycles", 4)))
case("none claims protection", "protects nothing",
     lambda r: patch(r, "safety/lockstep.json",
                     lambda d: d["profiles"]["p0"]["protected_harts"].append("hart0")))
case("none replicates state", "replicates nothing",
     lambda r: patch(r, "safety/lockstep.json",
                     lambda d: d["profiles"]["p0"].__setitem__(
                         "replicated_state", d["profiles"]["p0"]["replicable_on_enable"])))
case("missing safety manifest", "missing safety/lockstep.json",
     lambda r: os.remove(os.path.join(r, "safety", "lockstep.json")))
case("missing p3 declaration", "no declaration for profile p3",
     lambda r: patch(r, "safety/lockstep.json", lambda d: d["profiles"].pop("p3")))

# -- classification completeness from ACTUAL instantiated state ------------
case("p0 none drops VRF stored class", "may not omit real replicable state",
     drop_point("replicable_on_enable", "vrf-stored-state"))
case("p1 none drops FPR stored class", "may not omit real replicable state",
     drop_point("replicable_on_enable", "fpr-stored-state", profile="p1"), profile="p1")
case("p3 none drops GPR/PRF stored class", "may not omit real replicable state",
     drop_point("replicable_on_enable", "gpr-prf-stored-state", profile="p3"), profile="p3")
case("p0 none drops counter/time class", "may not omit real replicable state",
     drop_point("replicable_on_enable", "counter-time-state"))
case("p2 drops vector descriptor class", "may not omit real replicable state",
     drop_point("replicable_on_enable", "vector-descriptor-element-result", profile="p2"), profile="p2")

# -- enabled-mode delivery gating -------------------------------------------
case("dcls requested, undelivered", "not delivered",
     lambda r: patch(r, "safety/lockstep.json",
                     lambda d: d["profiles"]["p0"].__setitem__("mode", "dcls-lockstep")))
case("tmr requested, voter task unregistered", "not delivered",
     lambda r: patch(r, "safety/lockstep.json",
                     lambda d: d["profiles"]["p0"].__setitem__("mode", "tmr-lockstep")))
case("dcls gate task undelivered", "not delivered",
     lambda r: (patch(r, "safety/lockstep.json",
                      lambda d: d["profiles"]["p0"].__setitem__("mode", "dcls-lockstep")),
                patch(r, "status/implementation_status.json",
                      lambda d: [d["delivered_tasks"].remove(t) for t in VER if t in d["delivered_tasks"]])))

# -- enabled-mode consistency (delivery faked) -------------------------------
case("non-fail-closed DCLS (fault_action none)", "non-fail-closed",
     lambda r: (fully_enable(r),
                patch(r, "safety/lockstep.json",
                      lambda d: d["profiles"]["p0"]["policies"].__setitem__("fault_action", "none"))))
case("non-fail-closed DCLS (unknown action)", "not in enum",
     lambda r: (fully_enable(r),
                patch(r, "safety/lockstep.json",
                      lambda d: d["profiles"]["p0"]["policies"].__setitem__("fault_action", "report_only"))))
case("DCLS drops counter observation", "observation alignment",
     lambda r: (fully_enable(r),
                patch(r, "safety/lockstep.json",
                      lambda d: d["profiles"]["p0"].__setitem__(
                          "observation_points",
                          [p for p in d["profiles"]["p0"]["observation_points"]
                           if p != "counter-time-state"]))))
case("DCLS with empty observation points", "declares no observation points",
     lambda r: fully_enable(r, points=[]))
case("invalid shadow delay (null)", "invalid shadow delay",
     lambda r: fully_enable(r, delay=None))
case("invalid shadow delay (negative)", "< minimum 0",
     lambda r: (fully_enable(r),
                patch(r, "safety/lockstep.json",
                      lambda d: d["profiles"]["p0"].__setitem__("shadow_delay_cycles", -2))))
case("unprotected shared domain", "AI-21",
     lambda r: (enable(r),
                patch(r, "safety/lockstep.json",
                      lambda d: d["profiles"]["p0"]["shared_domains"][0].update(
                          protection=None, residual_risk="still unprotected"))))
case("domain states neither protection nor risk", "exactly one of protection or residual_risk",
     lambda r: patch(r, "safety/lockstep.json",
                     lambda d: d["profiles"]["p0"]["shared_domains"][0].update(
                         protection=None, residual_risk=None)))
case("partial replication claim", "partial-replication",
     lambda r: (fully_enable(r),
                patch(r, "safety/lockstep.json",
                      lambda d: d["profiles"]["p0"].__setitem__(
                          "replicated_state", d["profiles"]["p0"]["replicable_on_enable"][:-1]))))
def replicated_outside_classification(root):
    fully_enable(root)
    # Move vrf-stored-state out of replicable and into replicated only: the
    # replicated point then sits outside the classification (and replicable
    # misses a required point; both failures name the same defect).
    def edit(d):
        decl = d["profiles"]["p0"]
        decl["replicable_on_enable"] = [
            i for i in decl["replicable_on_enable"] if i["point"] != "vrf-stored-state"]
        decl["replicated_state"] = [
            i for i in decl["replicated_state"] if i["point"] != "vrf-stored-state"]
        decl["replicated_state"].append(
            {"point": "vrf-stored-state", "surfaces": ["bogus"]})
    patch(root, "safety/lockstep.json", edit)

case("replicated point outside classification", "outside the replicable_on_enable",
     replicated_outside_classification)

case("protected hart beyond profile harts", "not additional architectural harts",
     lambda r: fully_enable(r, harts=["hart5"]))
case("no protected resources", "must state which resources",
     lambda r: fully_enable(r, resources=[]))
case("debug policy left normal in DCLS", "fail-closed policy set",
     lambda r: (fully_enable(r),
                patch(r, "safety/lockstep.json",
                      lambda d: d["profiles"]["p0"]["policies"].__setitem__("debug", "normal-unrestricted"))))

# -- p2: V claimed, vector observation omitted -------------------------------
def p2_vector_gap(root):
    fully_enable(root, profile="p2")
    patch(root, "safety/lockstep.json",
          lambda d: d["profiles"]["p2"].__setitem__(
              "observation_points",
              [p for p in d["profiles"]["p2"]["observation_points"]
               if p != "vector-descriptor-element-result"]))
case("p2 claims V, vector observation omitted", "observation alignment",
     p2_vector_gap, profile="p2")

# -- generator fail-closed via --config-root ---------------------------------
work, root = sandbox()
try:
    patch(root, "safety/lockstep.json",
          lambda d: d["profiles"]["p0"].__setitem__("mode", "dcls-lockstep"))
    out = os.path.join(work, "out")
    proc = subprocess.run(
        [sys.executable, os.path.join(REPO, "tools", "gen_manifest.py"),
         "--profile", "p0", "--out", out, "--config-root", root],
        capture_output=True, text=True, cwd=REPO)
    wrote = bool(os.path.exists(out) and os.listdir(out))
    if proc.returncode == 0 or wrote or "not delivered" not in proc.stderr:
        failures.append("generator config-gate refusal")
        print("GENERATOR   :", proc.returncode, wrote, proc.stderr[-400:])
    else:
        print("rejected     : %-46s -> gen exit %d, nothing written" % ("generator config-gate refusal", proc.returncode))
finally:
    shutil.rmtree(work, ignore_errors=True)

work, root = sandbox()
try:
    fully_enable(root)  # consistent dcls: only the generator's own gate remains
    out = os.path.join(work, "out")
    proc = subprocess.run(
        [sys.executable, os.path.join(REPO, "tools", "gen_manifest.py"),
         "--profile", "p0", "--out", out, "--config-root", root],
        capture_output=True, text=True, cwd=REPO)
    wrote = bool(os.path.exists(out) and os.listdir(out))
    if proc.returncode == 0 or wrote or "refuses to emit" not in proc.stderr:
        failures.append("generator second gate")
        print("GENERATOR2  :", proc.returncode, wrote, proc.stderr[-400:])
    else:
        print("rejected     : %-46s -> gen exit %d, nothing written" % ("generator refuses consistent dcls", proc.returncode))
finally:
    shutil.rmtree(work, ignore_errors=True)

print()
if failures:
    print("FAILED:", failures); sys.exit(1)
print("all negative controls rejected for the right reason")
