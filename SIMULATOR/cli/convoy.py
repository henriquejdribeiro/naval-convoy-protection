#!/usr/bin/env python3
"""
convoy.py — headless arrow-key launcher for the naval-convoy-protection PoCs.

The non-visual counterpart to SIMULATOR/world: run a PoC end-to-end and watch
the data + logs in the terminal, no browser scene. Arrow keys move, Enter
selects, Ctrl+C quits — you never type anything.

    pip install questionary
    python3 SIMULATOR/cli/convoy.py

Scripted (non-interactive, optional):
    python3 SIMULATOR/cli/convoy.py --poc poc1 --scenario both-safe
    python3 SIMULATOR/cli/convoy.py --poc poc2
    python3 SIMULATOR/cli/convoy.py --down all
"""
from __future__ import annotations
import argparse, os, shutil, subprocess, sys, threading, time, datetime
from pathlib import Path
import questionary
from questionary import Choice

REPO_ROOT = Path(__file__).resolve().parents[2]   # SIMULATOR/cli/convoy.py -> repo root

def clear_screen():
    os.system("cls" if os.name == "nt" else "clear")

def _find_git_bash() -> str:
    """Resolve Git Bash's bash — NOT WSL's System32\\bash.exe, which has a
    different docker daemon view and /mnt/c paths the pipeline isn't built for."""
    override = os.environ.get("CONVOY_BASH")
    if override and Path(override).exists():
        return override
    cands = []
    exe = os.environ.get("EXEPATH")          # set when launched from Git Bash
    if exe:
        cands += [Path(exe) / "bin" / "bash.exe", Path(exe) / "usr" / "bin" / "bash.exe"]
    cands += [
        Path(r"C:\Program Files\Git\bin\bash.exe"),
        Path(r"C:\Program Files\Git\usr\bin\bash.exe"),
        Path(r"C:\Program Files (x86)\Git\bin\bash.exe"),
    ]
    for c in cands:
        if Path(c).exists():
            return str(c)
    return shutil.which("bash") or "bash"     # last resort (may be WSL)

BASH = _find_git_bash()

POCS = {
    "poc1": {
        "title": "PoC1 — corridor clearance (2 swarms x 5 drones -> dual-safe advance)",
        "script0": REPO_ROOT / "SIMULATOR/poc1/demo/scripts/script0_devops.sh",
        "scenarios_dir": REPO_ROOT / "SIMULATOR/poc1/demo/scenarios",
        "pick_scenario": True,
        "default_scenario": "both-safe",
    },
    "poc2": {
        "title": "PoC2 — RoE force-protection kill chain (detector->leader->interceptor->BDA)",
        "script0": REPO_ROOT / "SIMULATOR/poc2/demo/scripts/script0_devops.sh",
        "scenarios_dir": REPO_ROOT / "SIMULATOR/poc2/demo/scenarios",
        "pick_scenario": False,          # only 'default' exists
        "default_scenario": "default",
    },
}
TEARDOWN = REPO_ROOT / "DEVOPS/teardown.sh"


def sh(cmd, extra_env=None, log_path=None):
    """Run a command from the repo root, streaming its output live.
    If log_path is set, also tee all output to that file (for pipeline.log)."""
    if cmd and cmd[0] == "bash":
        cmd = [BASH] + cmd[1:]
    env = dict(os.environ)
    if extra_env:
        env.update(extra_env)
    print(f"\n$ {' '.join(cmd)}\n", flush=True)
    if not log_path:
        return subprocess.run(cmd, cwd=str(REPO_ROOT), env=env).returncode
    with open(log_path, "w", encoding="utf-8", errors="replace") as lf:
        p = subprocess.Popen(cmd, cwd=str(REPO_ROOT), env=env,
                             stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                             text=True, encoding="utf-8", errors="replace", bufsize=1)
        for line in p.stdout:
            sys.stdout.write(line); sys.stdout.flush()
            lf.write(line); lf.flush()
        p.wait()
        return p.returncode


def rel(p: Path) -> str:
    return p.relative_to(REPO_ROOT).as_posix()

# ── performance capture (host side) ──────────────────────────────────────────
# Wraps a normal run: samples `docker stats` into stats.log, then collects each
# container's logs. orchestrate_poc1.sh fills phases.txt + prove_splits.txt
# itself (it knows the real phase boundaries). All of it lands in
# SIMULATOR/poc1/demo/runs/metrics-<ts>/ — the path SIMULATOR/world/serve.py
# auto-selects (newest) for its performance panel.

def _docker(args):
    return subprocess.run(["docker"] + args, capture_output=True, text=True,
                          encoding="utf-8", errors="replace")


class StatsSampler(threading.Thread):
    """Append '<epoch> convoy-x=cpu%/memMiB convoy-y=...' once per interval."""
    def __init__(self, out_path, interval=3.0):
        super().__init__(daemon=True)
        self.out_path, self.interval = out_path, interval
        self._stopper = threading.Event()          # NOT _stop — Thread._stop is internal

    def run(self):
        fmt = "{{.Name}}={{.CPUPerc}}/{{.MemUsage}}"
        with open(self.out_path, "a", encoding="utf-8") as f:
            while not self._stopper.is_set():
                r = _docker(["stats", "--no-stream", "--format", fmt])
                parts = [ln.strip().split(" / ")[0]           # drop the mem-limit half
                         for ln in r.stdout.splitlines()
                         if ln.strip().startswith("convoy-")]
                if parts:
                    f.write(f"{int(time.time())} {' '.join(parts)}\n"); f.flush()
                self._stopper.wait(self.interval)

    def stop(self):
        self._stopper.set()


def _collect_logs(run_dir: Path):
    names = _docker(["ps", "-a", "--format", "{{.Names}}",
                     "--filter", "name=convoy-"]).stdout.split()
    for n in names:
        r = _docker(["logs", n])
        (run_dir / "logs" / f"{n}.log").write_text(r.stdout + r.stderr,
                                                    encoding="utf-8", errors="replace")
    # timestamped prover logs -> the Stone-prove split parser needs the -t stamps
    for sw in ("alpha", "bravo"):
        r = _docker(["logs", "-t", f"convoy-prover-api-{sw}"])
        if r.stdout or r.stderr:
            (run_dir / f"prover-{sw}.t.log").write_text(r.stdout + r.stderr,
                                                        encoding="utf-8", errors="replace")


def run_poc_metrics(poc, scenario):
    """PoC1-only: capture a run into metrics-<ts>/ for the 3D world's perf panel."""
    ts = datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
    rel_run = f"SIMULATOR/poc1/demo/runs/metrics-{ts}"
    run_dir = REPO_ROOT / rel_run
    (run_dir / "logs").mkdir(parents=True, exist_ok=True)
    (run_dir / "docker-images.txt").write_text(_docker(["images"]).stdout,
                                                encoding="utf-8", errors="replace")
    sampler = StatsSampler(str(run_dir / "stats.log"))
    sampler.start()
    print(f"\n[metrics] capturing -> {rel_run}/  (sampling docker stats every 3s)")
    try:
        rc = run_poc(poc, scenario, metrics_dir=rel_run,
                     log_path=str(run_dir / "pipeline.log"))
    finally:
        sampler.stop(); sampler.join(timeout=10)
        _collect_logs(run_dir)                 # containers still up (teardown is later)
    print(f"[metrics] saved -> {rel_run}/")
    print("[metrics] view it: python3 SIMULATOR/world/serve.py  (perf panel auto-loads the newest run)")
    return rc

def list_scenarios(poc):
    d = POCS[poc]["scenarios_dir"]
    return sorted(p.name for p in d.iterdir() if p.is_dir()) if d.is_dir() else []


def run_poc(poc, scenario, metrics_dir=None, log_path=None):
    cfg = POCS[poc]
    if not cfg["script0"].exists():
        print(f"! missing entry script: {cfg['script0']}")
        return 1
    extra = {"CONVOY_SCENARIO": scenario} if cfg["pick_scenario"] else {}
    if metrics_dir:
        extra["CONVOY_METRICS_DIR"] = metrics_dir
    print(f"\n> {cfg['title']}")
    if cfg["pick_scenario"]:
        print(f"  scenario: {scenario}")
        if scenario != "both-safe":
            print("  note: only 'both-safe' reaches dual-safe + advance; other "
                  "scenarios demonstrate the L1 gate HOLDING (expected no-advance).")
    return sh(["bash", rel(cfg["script0"])], extra_env=extra, log_path=log_path)


def interactive():
    stack_clean = False   # unknown at launch -> teardown before the first run
    while True:
        choice = questionary.select(
            "convoy — headless PoC launcher  (data + logs, no visual 3D world)",
            choices=[
                Choice(POCS["poc1"]["title"], "poc1"),
                Choice(POCS["poc2"]["title"], "poc2"),
                Choice("Quit", "quit"),
            ],
        ).ask()
        if choice in (None, "quit"):
            print("bye.")
            return 0

        poc = choice
        if POCS[poc]["pick_scenario"]:
            scns = list_scenarios(poc)
            if not scns:
                print(f"! no scenarios under {POCS[poc]['scenarios_dir']}")
                continue
            scenario = questionary.select("Scenario:", choices=scns + ["(back)"]).ask()
            if scenario in (None, "(back)"):
                continue
        else:
            scenario = POCS[poc]["default_scenario"]

        # run mode — performance capture is PoC1-only (serve.py only reads poc1/demo/runs)
        if poc == "poc1":
            mode = questionary.select("Run mode:", choices=[
                Choice("Run only", "run"),
                Choice("Run + capture performance metrics (for the 3D world's perf panel)", "metrics"),
                Choice("(back)", "back"),
            ]).ask()
            if mode in (None, "back"):
                continue
        else:
            mode = "run"

        # Guarantee a clean stack before running (PoCs can't coexist + reruns need
        # fresh deterministic state). Skipped if we already tore down on the way here.
        if not stack_clean:
            sh(["bash", rel(TEARDOWN), "all"])
        rc = run_poc_metrics(poc, scenario) if mode == "metrics" else run_poc(poc, scenario)
        stack_clean = False
        print(f"\n[convoy] run exited with code {rc}")

        nxt = questionary.select("Next:", choices=[
            Choice("Teardown + clear screen + return to menu", "clear"),
            Choice("Teardown + return to menu (keep output above)", "keep"),
            Choice("Quit (leave stack up)", "quit"),
        ]).ask()
        if nxt in (None, "quit"):
            return rc
        # both return paths tear down — required before anything can run again
        sh(["bash", rel(TEARDOWN), "all"])
        stack_clean = True
        if nxt == "clear":
            clear_screen()
        # loop back to the main menu on a clean, run-ready stack


def main():
    ap = argparse.ArgumentParser(
        description="Headless launcher for the naval-convoy PoCs (no visual "
                    "world). Run with no args for the arrow-key menu.")
    ap.add_argument("--poc", choices=list(POCS))
    ap.add_argument("--scenario", help="PoC1 scenario (default both-safe); ignored for PoC2")
    ap.add_argument("--down", choices=["all", "poc1", "poc2"], help="Teardown and exit")
    ap.add_argument("--no-teardown-first", action="store_true",
                    help="With --poc: skip the pre-run teardown")
    args = ap.parse_args()

    if args.down:
        return sh(["bash", rel(TEARDOWN), args.down])
    if args.poc:
        if not args.no_teardown_first:
            sh(["bash", rel(TEARDOWN), "all"])
        return run_poc(args.poc, args.scenario or POCS[args.poc]["default_scenario"])
    return interactive()


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        print("\n[convoy] interrupted.")
        sys.exit(130)