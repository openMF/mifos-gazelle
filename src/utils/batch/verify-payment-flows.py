#!/usr/bin/env python3
"""verify-payment-flows.py: run Gazelle's payment-flow checks one after another and write one report (GAZ-380).

Runs, in order, the scripts that each check one payment flow on the deployed Gazelle (see flow_checks.py):
  endpoints, single payments through the switch and on-us, batches, batch authorization by the payer's bank,
  GovStack rejections and prepayment validation, vouchers; and with --e2e the Payment Hub e2e suite.

Each script runs as it would by hand, and its output is shown as it comes. At the end you get a table of what
passed, and a Markdown report with every check each script made and its full output (default:
/tmp/gazelle-verify-<date>-<time>/REPORT.md), to attach to a PR or a release check.

Usage:
  verify-payment-flows.py                    every check except the e2e suite (about 10 minutes)
  verify-payment-flows.py --only vouchers batches
  verify-payment-flows.py --skip endpoints --e2e
  verify-payment-flows.py --list
Exit code 0 when every check run passes, 1 when one fails, 2 when the endpoint check fails (the rest are skipped:
nothing else can pass with Gazelle down; --keep-going runs them anyway).
"""

import argparse
import datetime
import os
import signal
import subprocess
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from flow_checks import BY_KEY, CHECKS, UTILS, argv_for, check_items, installed, lines_of, plain, spawn, stop  # noqa: E402

GREEN, RED, YELLOW, BOLD, RESET = "\033[32m", "\033[31m", "\033[33m", "\033[1m", "\033[0m"


def parse_args():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--only", nargs="+", metavar="CHECK", choices=list(BY_KEY), help="run only these checks")
    p.add_argument("--skip", nargs="+", metavar="CHECK", choices=list(BY_KEY), default=[], help="leave these out")
    p.add_argument("--e2e", action="store_true", help="also run the e2e suite (about 12 more minutes)")
    p.add_argument("--keep-going", action="store_true", help="run the rest even when the endpoint check fails")
    p.add_argument("--out", help="report directory (default: /tmp/gazelle-verify-<date>-<time>)")
    p.add_argument("--list", action="store_true", help="list the checks and what each proves, then exit")
    return p.parse_args()


CURRENT = None     # the check running now: a stop (Ctrl-C, SIGTERM) ends it too, not only this script


def on_stop(signum, _frame):
    if CURRENT:
        stop(CURRENT)
    print(f"\nStopped (signal {signum}).", flush=True)
    sys.exit(130)


def run(check, log_path):
    """Run one check, echo and log its output; (exit code, seconds, output lines)."""
    argv = argv_for(check)
    lines, start = [], time.monotonic()
    global CURRENT
    with open(log_path, "w") as log:
        log.write("$ " + " ".join(argv) + "\n\n")
        proc = CURRENT = spawn(argv)
        for line in lines_of(proc):
            print("    " + line, flush=True)
            log.write(plain(line) + "\n")
            lines.append(line)
        code = proc.wait()
        CURRENT = None
    return code, time.monotonic() - start, lines


def report(path, started, results, cluster):
    md = [f"# Gazelle payment-flow checks, {started:%Y-%m-%d %H:%M} UTC", ""]
    md += [f"Cluster: {cluster}", ""] if cluster else []
    passed = sum(1 for r in results if r["code"] == 0)
    md += [f"**{passed} of {len(results)} checks passed.**", "",
           "| Check | Result | Time | What it proves |", "|---|---|---|---|"]
    for r in results:
        c = r["check"]
        result = "skipped" if r["code"] is None else ("PASS" if r["code"] == 0 else f"FAIL (exit {r['code']})")
        md.append(f"| {c.title} | {result} | {r['secs'] / 60:.1f} min | {c.proves} |")
    for r in results:
        c = r["check"]
        md += ["", f"## {c.title}", "", f"`{' '.join(argv_for(c)).replace(os.path.expanduser('~'), '~')}`", ""]
        if r["code"] is None:
            md.append(f"Skipped: {r.get('why', '')}")
            continue
        items = check_items(r["lines"])
        if items:
            md += [f"- {'✓' if ok else ('?' if ok is None else '✗')} {text}" for ok, text in items]
        else:
            md.append("(the script lists no individual checks: its exit code is the result)")
        md += ["", f"Full output: [{os.path.basename(r['log'])}]({os.path.basename(r['log'])})"]
    with open(path, "w") as f:
        f.write("\n".join(md) + "\n")


def cluster_line():
    try:
        nodes = subprocess.run(["kubectl", "get", "nodes", "-o",
                                "jsonpath={range .items[*]}{.metadata.name} ({.status.nodeInfo.kubeletVersion}) {end}"],
                               capture_output=True, text=True, timeout=15).stdout.strip()
        return nodes
    except (OSError, subprocess.TimeoutExpired):
        return ""


def main():
    signal.signal(signal.SIGTERM, on_stop)
    signal.signal(signal.SIGINT, on_stop)
    args = parse_args()
    if args.list:
        for c in CHECKS:
            print(f"{c.key:22} ~{c.minutes:>2} min{'  (only with --e2e)' if c.optional else ''}\n"
                  f"{'':22} {c.proves}")
        return 0
    chosen = [c for c in CHECKS if (c.key in args.only if args.only else (not c.optional or args.e2e))
              and c.key not in args.skip]
    started = datetime.datetime.now(datetime.timezone.utc)
    out = args.out or f"/tmp/gazelle-verify-{started:%Y%m%d-%H%M}"
    os.makedirs(out, exist_ok=True)
    print(f"{BOLD}Running {len(chosen)} checks, about {sum(c.minutes for c in chosen)} minutes. Report: {out}/REPORT.md{RESET}")

    results, gate_failed = [], False
    for i, c in enumerate(chosen, 1):
        if gate_failed and not args.keep_going:
            results.append({"check": c, "code": None, "secs": 0, "lines": [], "why": "the endpoint check failed"})
            continue
        if not installed(c):
            print(f"\n{BOLD}[{i}/{len(chosen)}] {c.title}{RESET}: {YELLOW}skipped{RESET}, not in this Gazelle "
                  f"({os.path.relpath(c.argv[1], UTILS)} is missing)")
            results.append({"check": c, "code": None, "secs": 0, "lines": [], "not_installed": True,
                            "why": f"not in this Gazelle: {os.path.relpath(c.argv[1], UTILS)} is missing"})
            continue
        print(f"\n{BOLD}[{i}/{len(chosen)}] {c.title}{RESET}\n    {c.proves}")
        log = os.path.join(out, f"{i:02d}-{c.key}.log")
        code, secs, lines = run(c, log)
        results.append({"check": c, "code": code, "secs": secs, "lines": lines, "log": log})
        print(f"    {GREEN + 'PASS' if code == 0 else RED + f'FAIL (exit {code})'}{RESET} in {secs / 60:.1f} min")
        gate_failed = gate_failed or (c.key == "endpoints" and code != 0)
        report(os.path.join(out, "REPORT.md"), started, results, cluster_line())

    report(os.path.join(out, "REPORT.md"), started, results, cluster_line())
    print(f"\n{BOLD}Summary{RESET}")
    for r in results:
        mark = f"{YELLOW}skipped{RESET}" if r["code"] is None else (f"{GREEN}PASS{RESET}" if r["code"] == 0 else f"{RED}FAIL{RESET}")
        print(f"  {mark:20} {r['check'].title}")
    print(f"Report: {out}/REPORT.md")
    if gate_failed:
        return 2
    # a check this Gazelle doesn't have is skipped, not failed
    return 0 if all(r["code"] == 0 or r.get("not_installed") for r in results) else 1


if __name__ == "__main__":
    sys.exit(main())
