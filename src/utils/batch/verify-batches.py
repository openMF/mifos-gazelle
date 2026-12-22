#!/usr/bin/env python3
"""
verify-batches.py

Submits and verifies bulk batch scenarios via the operations-app REST API.

Default: all 5 non-Mastercard scenarios.
  1. Mojaloop  / Non-GovStack  (tenant: greenbank)
  2. Closedloop / Non-GovStack  (tenant: redbank)
  3. Mojaloop  / GovStack       (tenant: greenbank --govstack)
  4. Closedloop / GovStack       (tenant: redbank   --govstack)
  5. Programme / Closedloop at redbank (tenant: greenbank --govstack, programme SocialWelfare):
     greenbank's programme pays redbank's customers; the rows are handed to redbank and paid
     there on-us from the programme's account at redbank (PHEE-486, GAZ-381)

Usage:
  ./verify-batches.py                    # uses config/config.ini (project default)
  ./verify-batches.py -c ~/tomconfig.ini
  ./verify-batches.py --timeout 180
  ./verify-batches.py -I                 # interactive — choose scenarios + options

Exit status:
  0  every scenario passed
  1  a scenario failed, timed out, wasn't submitted, or left transfers UNKNOWN
     (Payment Hub doesn't know whether the switch committed them, the payer's
     hold is kept, and an operator has to decide)
  2  setup problem (config or CSV file missing, MifosX data not loaded)
"""

import contextlib
import csv
import json
import subprocess
import importlib.util
import io
import sys
import time
import argparse
import requests
import urllib3
from concurrent.futures import ThreadPoolExecutor, as_completed
from pathlib import Path

urllib3.disable_warnings(urllib3.exceptions.InsecureRequestWarning)

# ---------------------------------------------------------------------------
# Load shared utilities
# ---------------------------------------------------------------------------
_SCRIPT_DIR = Path(__file__).parent

def _load_module(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod

_utils = _load_module("batch_utils", _SCRIPT_DIR / "batch_utils.py")
_submit = _load_module("submit_batch", _SCRIPT_DIR / "submit-batch.py")

load_config           = _utils.load_config
get_gazelle_domain    = _utils.get_gazelle_domain
ops_headers           = _utils.ops_headers
set_ops_config        = _utils.set_ops_config
FALLBACK_TENANTS      = _utils.FALLBACK_TENANTS
check_data_loaded     = _utils.check_data_loaded
count_zeebe_incidents = _utils.count_zeebe_incidents
get_k8s_error_pods    = _utils.get_k8s_error_pods
get_pod_states        = _utils.get_pod_states
run_submit            = _submit.run_submit
DEFAULT_SECRET_KEY    = _submit.DEFAULT_SECRET_KEY

# ---------------------------------------------------------------------------
# Paths / constants
# ---------------------------------------------------------------------------
DEFAULT_CFG    = Path(__file__).parent.parent.parent.parent / "config" / "config.ini"
MOJALOOP_CSV   = _SCRIPT_DIR / "bulk-gazelle-mojaloop-4.csv"
CLOSEDLOOP_CSV = _SCRIPT_DIR / "bulk-gazelle-closedloop-4.csv"

SCENARIOS = [
    {
        "name":          "Mojaloop / Non-GovStack",
        "csv":           MOJALOOP_CSV,
        "tenant":        "greenbank",
        "govstack":      False,
        "stall_timeout": 180,   # mojaloop through vNext switch takes longer
    },
    {
        "name":     "Closedloop / Non-GovStack",
        "csv":      CLOSEDLOOP_CSV,
        "tenant":   "redbank",
        "govstack": False,
    },
    {
        "name":          "Mojaloop / GovStack",
        "csv":           MOJALOOP_CSV,
        "tenant":        "greenbank",
        "govstack":      True,
        "stall_timeout": 180,
    },
    {
        "name":     "Closedloop / GovStack",
        "csv":      CLOSEDLOOP_CSV,
        "tenant":   "redbank",
        "govstack": True,
    },
    {
        # The same redbank payees, now paid by greenbank's programme: the payer columns are replaced
        # by the programme's account (bulk-processor's budget-account.*), the CLOSEDLOOP rows are
        # handed to redbank, checked there (payee accounts, the programme's funds) and paid on-us.
        # Results are read from greenbank, where the programme batch was submitted.
        "name":                    "Programme / Closedloop at redbank",
        "csv":                     CLOSEDLOOP_CSV,
        "tenant":                  "greenbank",
        "govstack":                True,
        "registering_institution": "greenbank",
        "program":                 "SocialWelfare",
        "stall_timeout":           180,   # two flows: the programme batch, then redbank's crediting batch
    },
]

# ---------------------------------------------------------------------------
# ANSI colours
# ---------------------------------------------------------------------------
GREEN  = "\033[92m"
RED    = "\033[91m"
YELLOW = "\033[93m"
CYAN   = "\033[96m"
BOLD   = "\033[1m"
RESET  = "\033[0m"

def ok(msg):   return f"{GREEN}✓ {msg}{RESET}"
def fail(msg): return f"{RED}✗ {msg}{RESET}"
def warn(msg): return f"{YELLOW}⚠ {msg}{RESET}"
def info(msg): return f"{CYAN}{msg}{RESET}"
def bold(msg): return f"{BOLD}{msg}{RESET}"


# ---------------------------------------------------------------------------
# Batch submission — calls submit-batch.py directly (no subprocess)
# ---------------------------------------------------------------------------

def submit_scenario(scenario, config_path):
    """
    Run the submission pipeline for a scenario.
    Returns (batch_id: str|None, success: bool, correlation_id: str|None).
    """
    # Suppress the verbose per-step output from run_submit
    buf = io.StringIO()
    with contextlib.redirect_stderr(buf):
        response = run_submit(
            csv_file=scenario["csv"],
            config_path=config_path,
            tenant=scenario["tenant"],
            govstack=scenario["govstack"],
            registering_institution=scenario.get("registering_institution"),
            program=scenario.get("program"),
            secret_key=DEFAULT_SECRET_KEY,
            debug=False,
            show_curl=False,
        )

    if response is None:
        return None, False, None

    correlation_id = response.get("_correlationId")
    # Extract batch_id from PollingPath
    polling_path = response.get("PollingPath", "")
    if polling_path:
        # "/batch/Summary/<uuid>"
        parts = polling_path.rstrip("/").split("/")
        batch_id = parts[-1] if parts else None
        return batch_id, True, correlation_id

    return None, True, correlation_id  # submitted ok but no batch_id


# ---------------------------------------------------------------------------
# Operations-app API helpers
# ---------------------------------------------------------------------------

_ops_auth_warned = set()


def _ops_get(url, domain, tenant, timeout=15):
    """GET from ops API with the tenant header and a bearer token. Returns parsed JSON or None."""
    try:
        resp = requests.get(
            url,
            headers=ops_headers(domain, tenant),
            verify=False,
            timeout=timeout,
        )
        if resp.status_code == 200:
            return resp.json()
        if resp.status_code in (401, 403) and tenant not in _ops_auth_warned:
            _ops_auth_warned.add(tenant)
            print(warn(f"operations API refused the token for tenant {tenant}: HTTP {resp.status_code}"),
                  file=sys.stderr)
        return None
    except Exception as e:
        if isinstance(e, RuntimeError) and "operations API token" in str(e) and "token" not in _ops_auth_warned:
            _ops_auth_warned.add("token")
            print(warn(str(e)), file=sys.stderr)
        return None


# Cache so we only probe once per domain per process
_ops_api_host_cache = {}

def _resolve_ops_api_host(domain, tenant="greenbank"):
    """
    Return the subdomain prefix for the operations-app API backend.

    Standard mifos-gazelle: ops.{domain}
    GovStack cluster:       ops-bk.{domain}  (ops. is the web frontend there)

    Probes ops-bk first (it returns JSON for the API); if that returns HTML
    the standard deployment has ops. serving the API directly.
    """
    if domain in _ops_api_host_cache:
        return _ops_api_host_cache[domain]

    for prefix in ("ops-bk", "ops"):
        probe = f"https://{prefix}.{domain}/actuator/health"
        try:
            r = requests.get(probe, verify=False, timeout=5)
            ct = r.headers.get("content-type", "")
            # Spring Boot returns application/vnd.spring-boot.actuator.*
            # The Angular frontend returns text/html
            if "json" in ct and "html" not in ct:
                _ops_api_host_cache[domain] = prefix
                return prefix
        except Exception:
            pass

    _ops_api_host_cache[domain] = "ops"
    return "ops"


def fetch_batch_summary(domain, batch_id, tenant):
    host = _resolve_ops_api_host(domain, tenant)
    url = f"https://{host}.{domain}/api/v1/batch/{batch_id}?command=aggregate"
    return _ops_get(url, domain, tenant)


def fetch_batch_transfers(domain, batch_id, tenant, page_size=20):
    host = _resolve_ops_api_host(domain, tenant)
    url = f"https://{host}.{domain}/api/v1/batch/detail?batchId={batch_id}&pageSize={page_size}"
    data = _ops_get(url, domain, tenant)
    if data and "content" in data:
        return data["content"]
    return []


# ---------------------------------------------------------------------------
# Polling
# ---------------------------------------------------------------------------

FAILED_BATCH_NOTE = "Failed Batch Request"   # the importer's note on a batch whose flow failed


# where submit-batch.py points each batch's status push: the source-BB stand-in (GAZ-381)
CALLBACK_URL = _submit.SOURCE_BB_CALLBACK_BASE + "/batches/{}/callback"


def _in_cluster_http(method, url):
    """(status, body) of an HTTP call made from bulk-processor's pod (the stand-in has no ingress), or (None, error)."""
    try:
        out = subprocess.run(
            ["kubectl", "-n", "paymenthub", "exec", "deploy/paymenthub-ee-bulk-processor", "-c",
             "paymenthub-ee-bulk-processor", "--", "curl", "-s", "-X", method, "-w", "\n%{http_code}", url],
            capture_output=True, text=True, timeout=30)
        if out.returncode != 0:
            return None, out.stderr.strip()
        body, _, status = out.stdout.rpartition("\n")
        return int(status), body
    except (OSError, ValueError, subprocess.TimeoutExpired) as e:
        return None, str(e)


ACCOUNT_MAPPER = "http://paymenthub-ee-account-mapper:80"
MODALITIES = {"00", "01", "02", "03", "04"}   # ACCOUNT_ID, MSISDN, VOUCHER, WALLET_ID, VIRTUAL_ADDRESS
BANKS = {"greenbank", "bluebank", "redbank"}


def fetch_beneficiaries(institution, page_size=100):
    """Every beneficiary account-mapper holds for a registering institution, or raises RuntimeError."""
    records, page = [], 0
    while True:
        status, body = _in_cluster_curl(["-H", f"X-Registering-Institution-ID: {institution}",
                                         f"{ACCOUNT_MAPPER}/beneficiaries?page={page}&pageSize={page_size}"])
        if status != 200:
            raise RuntimeError(f"GET /beneficiaries for {institution}: HTTP {status} {body[:200]}")
        data = json.loads(body)
        records += data.get("content") or []
        if data.get("last", True):
            return records
        page += 1


def govstack_data_problems(scenarios):
    """GAZ-380: what's wrong with the account-mapper data the GovStack scenarios rely on, as messages; empty when
    it's right. Read-only. Each registering institution's records must have a two-digit payment modality (00-04),
    a financial address and a Gazelle bank, and the CSV's payees must be registered there. The batches use only
    the payee identity, address and bank, so a wrong modality (PHEE-474) would otherwise go unnoticed."""
    problems = []
    payees_by_institution = {}
    for scenario in scenarios:
        if not scenario["govstack"]:
            continue
        institution = scenario.get("registering_institution") or scenario["tenant"]
        with open(scenario["csv"], newline="") as f:
            payees = {row["payee_identifier"] for row in csv.DictReader(f)}
        payees_by_institution.setdefault(institution, set()).update(payees)
    for institution, payees in payees_by_institution.items():
        try:
            records = fetch_beneficiaries(institution)
        except (RuntimeError, ValueError) as e:
            problems.append(f"{institution}: can't read account-mapper's beneficiaries ({e})")
            continue
        numeric = [r for r in records if str(r.get("paymentModality")) in {"0", "1", "2", "3", "4"}]
        if numeric:
            problems.append(f"{institution}: {len(numeric)} {'beneficiary has' if len(numeric) == 1 else 'beneficiaries have'} a one-digit payment modality "
                            f"(e.g. {numeric[0].get('payeeIdentity')}: '{numeric[0].get('paymentModality')}'): "
                            "account-mapper stores the modality as a number and needs PHEE-474")
        for r in records:
            who = f"{institution}: beneficiary {r.get('payeeIdentity')}"
            modality = str(r.get("paymentModality"))
            if modality not in MODALITIES and r not in numeric:
                problems.append(f"{who} has payment modality '{modality}', not one of 00-04")
            if not (r.get("financialAddress") or "").strip():
                problems.append(f"{who} has no financial address")
            if r.get("bankingInstitutionCode") not in BANKS:
                problems.append(f"{who} has bank '{r.get('bankingInstitutionCode')}', not a Gazelle bank")
        registered = {r.get("payeeIdentity") for r in records}
        for payee in sorted(payees - registered):
            problems.append(f"{institution}: the CSV's payee {payee} isn't registered in account-mapper "
                            "(re-run generate-mifos-vnext-data.py)")
    return problems


def _in_cluster_curl(args):
    """(status, body) of a curl made from bulk-processor's pod with these extra arguments, or (None, error)."""
    try:
        out = subprocess.run(
            ["kubectl", "-n", "paymenthub", "exec", "deploy/paymenthub-ee-bulk-processor", "-c",
             "paymenthub-ee-bulk-processor", "--", "curl", "-s", "-w", "\n%{http_code}", *args],
            capture_output=True, text=True, timeout=30)
        if out.returncode != 0:
            return None, out.stderr.strip()
        body, _, status = out.stdout.rpartition("\n")
        return int(status), body
    except (OSError, ValueError, subprocess.TimeoutExpired) as e:
        return None, str(e)


def callback_receiver_present():
    """Whether the source-BB stand-in is up to receive batch callbacks: its readiness path answers 200 "ok".
    (It answered a PUT with 405, which the probe used; since GAZ-400 it stores vouchers' PUT callbacks.)"""
    status, body = _in_cluster_http("GET", _submit.SOURCE_BB_CALLBACK_BASE + "/")
    return status == 200 and body.strip() == "ok"


def wait_for_callback(correlation_id, timeout=60, poll_interval=5):
    """The batch's callback body as the stand-in received it, or None after the timeout (PHEE-545)."""
    deadline = time.time() + timeout
    while True:
        status, body = _in_cluster_http("GET", CALLBACK_URL.format(correlation_id))
        if status == 200:
            return body
        if time.time() >= deadline:
            return None
        time.sleep(poll_interval)


def batch_flow_failed(summary):
    """True if the batch's own flow failed (e.g. "Merge Failed"), whatever its transfers say."""
    notes = (summary or {}).get("notes") or ""
    return str(notes).startswith(FAILED_BATCH_NOTE)


def batch_verdict(summary, callback=None):
    """
    "PASS", "FAIL" or "UNKNOWN" for a finished batch summary (PHEE-477).
    UNKNOWN: no transfer failed, but some have an unknown outcome and need an operator.
    A batch with both failed and UNKNOWN transfers is FAIL; both counts are printed.
    A batch whose callback didn't reach the stand-in (PHEE-545) is FAIL.
    """
    s       = summary or {}
    total   = s.get("total",      0)
    succ    = s.get("successful", 0)
    failed  = s.get("failed",     0)
    ongoing = s.get("ongoing",    0)
    unknown = s.get("unknown",    0) or 0
    if batch_flow_failed(s) or failed > 0 or total == 0 or ongoing != 0 or callback == "missing":
        return "FAIL"
    if unknown > 0:
        return "UNKNOWN"
    return "PASS" if succ == total else "FAIL"


def wait_for_batch(domain, batch_id, tenant, timeout=600, poll_interval=5, stall_timeout=120,
                   on_progress=None, namespaces=("paymenthub",), pod_baseline=None):
    """
    Poll until ongoing==0, hard timeout, or stall with cluster errors.
    on_progress(successful, total) called each poll when summary is available.
    On stall: checks Zeebe incidents, and pods in `namespaces` that are in an error state
    or have restarted since `pod_baseline` was taken; resets the timer if all is healthy.
    """
    hard_deadline    = time.time() + timeout
    batch_start      = time.time()
    last_successful  = -1
    last_progress_at = time.time()
    last             = None

    while True:
        now     = time.time()
        elapsed = int(now - batch_start)
        summary = fetch_batch_summary(domain, batch_id, tenant)

        if summary is not None:
            last       = summary
            total      = summary.get("total",      0)
            ongoing    = summary.get("ongoing",    -1)
            successful = summary.get("successful", 0)

            if on_progress:
                on_progress(successful, total)

            if total > 0 and ongoing == 0:
                return last

            if successful > last_successful:
                last_progress_at = now
                last_successful  = successful

        timed_out = now >= hard_deadline
        stalled   = (now - last_progress_at) > stall_timeout

        if timed_out:
            break

        if stalled:
            incidents  = count_zeebe_incidents(domain)
            error_pods = get_k8s_error_pods(namespaces, pod_baseline)

            zeebe_ok = incidents is not None and incidents == 0
            k8s_ok   = error_pods is not None and len(error_pods) == 0

            if not zeebe_ok or not k8s_ok:
                print(warn(f"    stopped: stalled after {elapsed}s with errors detected"))
                if incidents and incidents > 0:
                    print(warn(f"    Zeebe: {incidents} active incident(s)"))
                if error_pods:
                    for p in error_pods:
                        print(warn(f"    Pod error: {p}"))
                break

            # System is healthy — reset stall timer and keep waiting silently
            last_progress_at = now

        time.sleep(poll_interval)

    final = fetch_batch_summary(domain, batch_id, tenant)
    return final if final is not None else last


# ---------------------------------------------------------------------------
# Display helpers
# ---------------------------------------------------------------------------

def print_sep(char="─", width=72):
    print(char * width)


def print_scenario_header(idx, scenario):
    print()
    print(bold(f"[{idx}] {scenario['name']}  (tenant: {scenario['tenant']})"))


def print_batch_result(summary, elapsed):
    if summary is None:
        print(warn("  Could not retrieve batch summary from operations-app"))
        return

    total      = summary.get("total",      0)
    successful = summary.get("successful", 0)
    failed     = summary.get("failed",     0)
    ongoing    = summary.get("ongoing",    0)
    unknown    = summary.get("unknown",    0) or 0
    status     = summary.get("status",     "?")
    pct_ok     = summary.get("successPercentage", "?")
    payer_fsp  = summary.get("payerFsp", "?")
    reg_inst   = summary.get("registeringInstitutionId", "?")

    print(f"  Status           : {status}")
    print(f"  Total            : {total}")
    print(f"  Successful       : {successful}  ({pct_ok}%)")
    print(f"  Failed           : {failed}")
    print(f"  Ongoing          : {ongoing}")
    print(f"  Unknown          : {unknown}")
    print(f"  Payer FSP        : {payer_fsp}")
    if reg_inst and reg_inst != "null":
        print(f"  Registering Inst : {reg_inst}")
    print(f"  Elapsed          : {elapsed:.1f}s")

    all_done = (ongoing == 0)
    if batch_flow_failed(summary):
        print(fail(f"  Batch flow FAILED: {summary.get('notes')}"))
    # "the switch said no" (failed, hold released) and "needs an operator" (unknown,
    # hold kept) are reported apart, and both can apply to one batch
    if all_done and failed > 0:
        print(fail(f"  {failed}/{total} transactions FAILED"))
    if all_done and unknown > 0:
        print(warn(f"  {unknown}/{total} transactions UNKNOWN — operator decision needed"))
    problems = failed > 0 or unknown > 0 or batch_flow_failed(summary)
    if all_done and not problems and successful == total and total > 0:
        print(ok(f"  ALL {total} transactions PASSED"))
    elif problems and all_done:
        pass   # reported above
    elif all_done and total == 0:
        print(warn("  Batch total=0 — transfers may not have started yet (try --timeout 240)"))
        print(warn("  For GovStack: run generate-mifos-vnext-data.py --regenerate if identity mapper is empty"))
    elif not all_done:
        print(warn(f"  {ongoing} transaction(s) still IN_PROGRESS after {elapsed:.0f}s"))
        print(warn(f"  Increase --stall-timeout if Zeebe workflows are still running"))
    else:
        print(warn(f"  Unexpected state: status={status}"))


def print_transfers(transfers):
    if not transfers:
        return
    print(f"\n  {'Payee MSISDN':<16} {'Payee FSP':<14} {'Status':<14} {'Amount':>8}  Error")
    print(f"  {'─'*14:<16} {'─'*12:<14} {'─'*12:<14} {'─'*8:>8}  {'─'*20}")
    for t in transfers:
        payee   = t.get("payeePartyId")  or "?"
        dfsp    = t.get("payeeDfspId")   or "?"
        status  = t.get("status")        or "?"
        amount  = t.get("amount")        or "?"
        err     = t.get("errorInformation") or ""
        err_str = str(err)[:30] if err else ""
        line    = f"  {str(payee):<16} {str(dfsp):<14} {str(status):<14} {str(amount):>8}  {err_str}"
        if status == "COMPLETED":
            print(f"{GREEN}{line}{RESET}")
        elif status == "FAILED":
            print(f"{RED}{line}{RESET}")
        elif status in ("UNKNOWN", "EXCEPTION"):
            print(f"{YELLOW}{line}{RESET}")
        else:
            print(line)


# ---------------------------------------------------------------------------
# Interactive mode
# ---------------------------------------------------------------------------

def _prompt(msg, default=None):
    suffix = f" [{default}]" if default is not None else ""
    print(f"{msg}{suffix}: ", end='', flush=True)
    try:
        val = input().strip()
    except EOFError:
        val = ''
    return val if val else (str(default) if default is not None else '')


def _prompt_yn(msg, default=False):
    hint = "[Y/n]" if default else "[y/N]"
    print(f"{msg} {hint}: ", end='', flush=True)
    try:
        val = input().strip().lower()
    except EOFError:
        val = ''
    if val in ('y', 'yes'):
        return True
    if val in ('n', 'no'):
        return False
    return default


def interactive_mode(args):
    """Fill in any missing args interactively."""
    print("\n" + "="*60)
    print("  BULK BATCH VERIFICATION")
    print("="*60)

    # 1. Config file
    cfg_str = _prompt("Config file", default=str(args.config))
    args.config = Path(cfg_str).expanduser()

    # 2. Scenarios
    print("\nScenarios (enter numbers separated by commas, or Enter for all):")
    for i, s in enumerate(SCENARIOS, 1):
        print(f"  {i}. {s['name']}  [{s['tenant']}]")
    print("Choice [all]: ", end='', flush=True)
    try:
        raw = input().strip().lower()
    except EOFError:
        raw = ''

    if raw and raw != 'a':
        selected = []
        for part in raw.split(','):
            part = part.strip()
            if part.isdigit() and 1 <= int(part) <= len(SCENARIOS):
                selected.append(SCENARIOS[int(part) - 1])
        args.scenarios = selected if selected else SCENARIOS
    else:
        args.scenarios = SCENARIOS

    # 3. Confirm
    scenario_names = ', '.join(s['name'] for s in args.scenarios)
    print(f"\n  Config    : {args.config}")
    print(f"  Scenarios : {scenario_names}")
    print()
    if not _prompt_yn("Run?", default=True):
        print("Aborted.")
        sys.exit(0)


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

def main():
    parser = argparse.ArgumentParser(
        description="Submit and verify bulk batch scenarios",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="""
Scenarios (default: all 5):
  1. Mojaloop  / Non-GovStack  --tenant greenbank
  2. Closedloop / Non-GovStack  --tenant redbank
  3. Mojaloop  / GovStack       --tenant greenbank --govstack
  4. Closedloop / GovStack       --tenant redbank   --govstack
  5. Programme / Closedloop at redbank
                               --tenant greenbank --govstack --registering-institution greenbank
                               --program SocialWelfare

Prerequisites for GovStack scenarios:
  identity-account-mapper must be populated — run:
    generate-mifos-vnext-data.py --regenerate

Before the GovStack scenarios, account-mapper's data is read back (GAZ-380): every
beneficiary of the registering institutions used has a two-digit payment modality
(00-04), a financial address and a Gazelle bank, and the CSV's payees are registered.
Skip it with --no-data-check.

Exit status: 0 all scenarios passed; 1 a scenario failed, timed out or wasn't
submitted; 2 setup problem (config or CSV missing, MifosX data not loaded,
account-mapper data wrong).
        """,
    )
    parser.add_argument("-c", "--config", type=lambda p: Path(p).expanduser(), default=DEFAULT_CFG,
                        help=f"Path to config.ini (default: {DEFAULT_CFG})")
    parser.add_argument("--timeout", type=int, default=600,
                        help="Hard max seconds to wait per batch (default: 600)")
    parser.add_argument("--stall-timeout", type=int, default=120,
                        help="Base stall timeout in seconds; mojaloop scenarios use 180s (default: 120)")
    parser.add_argument("--poll-interval", type=int, default=5,
                        help="Polling interval in seconds (default: 5)")
    parser.add_argument("--no-transfers", action="store_true",
                        help="Skip per-transfer detail output")
    parser.add_argument("--no-callback-check", action="store_true",
                        help="Don't check that each batch's callback reached the source-BB stand-in")
    parser.add_argument("--no-data-check", action="store_true",
                        help="Don't check account-mapper's data before the GovStack scenarios (GAZ-380)")
    parser.add_argument("--interactive", "-I", action="store_true",
                        help="Interactive mode — choose scenarios and options via prompts")
    args = parser.parse_args()

    # Default scenarios (can be overridden by interactive mode)
    args.scenarios = SCENARIOS

    # Auto-trigger interactive when stdin is a TTY (no explicit args given) or -I passed
    if args.interactive or sys.stdin.isatty():
        interactive_mode(args)

    if not args.config.exists():
        print(fail(f"Config file not found: {args.config}"))
        sys.exit(2)

    for csv_path in (MOJALOOP_CSV, CLOSEDLOOP_CSV):
        if not csv_path.exists():
            print(fail(f"CSV not found: {csv_path}"))
            print("  Run generate-example-csv-files.py first.")
            sys.exit(2)

    cfg    = load_config(args.config)
    domain = get_gazelle_domain(cfg)
    set_ops_config(cfg)

    data_ok, data_issues, data_hint = check_data_loaded(domain, config_path=args.config)
    if not data_ok:
        print(fail(f"\nError: MifosX data is not loaded:"))
        for issue in data_issues:
            print(f"  • {issue}")
        print(data_hint)
        sys.exit(2)

    # GAZ-380: the GovStack scenarios pass even if account-mapper stores wrong data, so read it back first.
    govstack = [s for s in args.scenarios if s["govstack"]]
    if govstack and not args.no_data_check:
        problems = govstack_data_problems(govstack)
        if problems:
            print(fail(f"\nError: account-mapper's GovStack data is wrong ({len(problems)} problem(s)):"))
            for problem in problems[:20]:
                print(f"  • {problem}")
            if len(problems) > 20:
                print(f"  • … and {len(problems) - 20} more")
            sys.exit(2)
        print(ok("account-mapper's GovStack data checked: two-digit modalities, addresses, banks, the CSV's payees"))

    # Namespaces the batch flows through. A restart in any of them while a batch is
    # stalled (e.g. a Mojaloop vNext Beta1 service that crashed and came back) counts
    # as a cluster error, so take a baseline of restart counts before submitting.
    namespaces = tuple(dict.fromkeys(
        cfg.get(section, key, fallback=default)
        for section, key, default in (("paymenthub", "PH_NAMESPACE", "paymenthub"),
                                      ("vnext", "VNEXT_NAMESPACE", "vnext"),
                                      ("mifosx", "MIFOSX_NAMESPACE", "mifosx"))))
    pod_baseline = get_pod_states(namespaces)

    print(bold(f"\nBULK BATCH VERIFICATION — {domain}"))
    print(f"Config: {args.config}  |  {len(args.scenarios)} scenario(s)\n")

    submissions = []

    for idx, scenario in enumerate(args.scenarios, start=1):
        print_scenario_header(idx, scenario)
        print(f"  Submitting…", end="", flush=True)
        t0 = time.time()

        try:
            batch_id, ok_flag, correlation_id = submit_scenario(scenario, args.config)
        except Exception as e:
            print(f"\r  {fail(f'Error: {e}')}")
            submissions.append({"scenario": scenario, "batch_id": None, "submitted": False})
            continue

        elapsed = time.time() - t0

        if ok_flag and batch_id:
            print(f"\r  {ok(f'Submitted ({elapsed:.1f}s)  batch_id: {batch_id}')}")
        elif ok_flag:
            print(f"\r  {warn('HTTP 2xx but no batch_id in response')}")
        else:
            print(f"\r  {fail('Submission FAILED')}")

        submissions.append({
            "scenario": scenario,
            "batch_id": batch_id,
            "correlation_id": correlation_id,
            "submitted": ok_flag and batch_id is not None,
        })

    pending = [s for s in submissions if s["submitted"]]
    skipped = [s for s in submissions if not s["submitted"]]

    print(bold(f"\nWaiting for {len(pending)} batch(es)…\n"))
    for sub in skipped:
        print(warn(f"  {sub['scenario']['name']}: skipped (not submitted)"))

    # Poll all submitted batches in parallel; print a line as each completes.
    import threading
    result_map  = {}                         # batch_id → {summary, elapsed}
    _print_lock = threading.Lock()
    _progress   = {}                         # batch_id → (name, successful, total, elapsed)
    _stop_prog  = threading.Event()

    def _print_result(msg):
        """Clear the progress line then print a completion line."""
        with _print_lock:
            print(f"\r\033[2K{msg}", flush=True)

    _wall_start = time.time()

    def _progress_thread():
        """Background thread: redraws the in-flight status line every 2s."""
        while not _stop_prog.wait(timeout=2):
            in_flight = list(_progress.values())
            if in_flight:
                wall = int(time.time() - _wall_start)
                parts = []
                for name, succ, total, _ in in_flight:
                    parts.append(f"{name}: {succ}/{total}" if total else f"{name}: waiting")
                line = f"  … [{wall}s/{args.timeout}s] " + "  |  ".join(parts)
                with _print_lock:
                    print(f"\r{line}\033[K", end="", flush=True)

    def _poll(sub):
        t0     = time.time()
        name   = sub["scenario"]["name"]
        bid    = sub["batch_id"]
        tenant = sub["scenario"]["tenant"]
        stall  = sub["scenario"].get("stall_timeout", args.stall_timeout)

        _progress[bid] = (name, 0, None, 0)   # visible immediately, total=None until first poll

        def _on_progress(successful, total):
            if total > 0:
                _progress[bid] = (name, successful, total, int(time.time() - t0))

        summary = wait_for_batch(
            domain, bid, tenant,
            timeout=args.timeout, poll_interval=args.poll_interval,
            stall_timeout=stall, on_progress=_on_progress,
            namespaces=namespaces, pod_baseline=pod_baseline,
        )
        return sub, summary, time.time() - t0

    prog_t = threading.Thread(target=_progress_thread, daemon=True)
    prog_t.start()

    with ThreadPoolExecutor(max_workers=max(len(pending), 1)) as ex:
        futures = {ex.submit(_poll, sub): sub for sub in pending}
        for future in as_completed(futures):
            try:
                sub, summary, elapsed = future.result()
            except Exception as e:
                sub      = futures[future]
                name     = sub["scenario"]["name"]
                batch_id = sub["batch_id"]
                _progress.pop(batch_id, None)
                _print_result(f"  {RED}✗{RESET} {name:<38} ERROR: {e}")
                result_map[batch_id] = {"summary": None, "elapsed": 0}
                continue

            name     = sub["scenario"]["name"]
            batch_id = sub["batch_id"]
            s        = summary or {}
            total    = s.get("total",      0)
            succ     = s.get("successful", 0)
            status   = s.get("status",     "?")
            verdict  = batch_verdict(s)
            marker   = {"PASS": f"{GREEN}✓{RESET}", "UNKNOWN": f"{YELLOW}?{RESET}"}.get(verdict, f"{RED}✗{RESET}")
            _progress.pop(batch_id, None)
            _print_result(f"  {marker} {name:<38} {succ}/{total} ok  ({elapsed:.0f}s)  [{status}]")
            result_map[batch_id] = {"summary": summary, "elapsed": elapsed}

    _stop_prog.set()
    prog_t.join()
    with _print_lock:
        print("\r\033[2K", end="", flush=True)   # clear any leftover progress line

    # Callbacks are checked only when the source-BB stand-in is deployed to receive them.
    check_callbacks = not args.no_callback_check and callback_receiver_present()
    if not args.no_callback_check and not check_callbacks:
        print(warn("  The source-BB stand-in isn't answering, so batch callbacks can't be received: not checking them"))

    # Print full details in original submission order.
    results = []
    print()
    for sub in submissions:
        scenario = sub["scenario"]
        batch_id = sub["batch_id"]

        if not sub["submitted"]:
            results.append({
                "name": scenario["name"], "submitted": False,
                "batch_id": None, "summary": None, "elapsed": 0,
            })
            continue

        r       = result_map.get(batch_id, {})
        summary = r.get("summary")
        elapsed = r.get("elapsed", 0)

        print(f"\n  {bold(scenario['name'])}  [{batch_id}]")
        print_batch_result(summary, elapsed)

        if not args.no_transfers:
            transfers = fetch_batch_transfers(domain, batch_id, scenario["tenant"])
            print_transfers(transfers)

        s_ = summary or {}
        counted = sum((s_.get(k) or 0) for k in ("successful", "failed", "ongoing", "unknown"))
        if summary and ((s_.get("unknown") or 0) > 0 or counted < (s_.get("total") or 0)):
            # always list these: they need an operator decision (PHEE-477). Filtered here: the bff's
            # ?status= filter only matches transfers stored under the parent batch id, and sub-batch
            # transfers are stored under their sub-batch id
            waiting = fetch_batch_transfers(domain, batch_id, scenario["tenant"], page_size=500)
            unknown_t = [t for t in waiting if t.get("status") == "UNKNOWN"]
            exception_t = [t for t in waiting if t.get("status") == "EXCEPTION"]
            if unknown_t:
                print(warn("\n  Transfers with an UNKNOWN outcome (payer's hold kept):"))
                print_transfers(unknown_t)
            if exception_t:
                # not in the summary's counts: booking or releasing the payer's funds failed
                print(warn(f"\n  {len(exception_t)} transaction(s) EXCEPTION — booking or releasing the funds failed, operator decision needed:"))
                print_transfers(exception_t)

        # the batch's callback (PHEE-545): checked only when the stand-in can receive it
        callback = "skipped"
        if check_callbacks and sub.get("correlation_id"):
            body = wait_for_callback(sub["correlation_id"])
            if body is None:
                callback = "missing"
                print(fail("  Callback: none reached the source-BB stand-in within 60s"))
            else:
                callback = "received"
                print(ok(f"  Callback: received ({body[:120]})"))

        results.append({
            "name": scenario["name"],
            "submitted": True,
            "batch_id": batch_id,
            "summary": summary,
            "elapsed": elapsed,
            "callback": callback,
        })

    print(bold("\nSUMMARY"))
    print(f"  {'Scenario':<35} {'Total':>5} {'OK':>5} {'Fail':>5} {'Unk':>5}  Result")
    print(f"  {'─'*33:<35} {'─'*5:>5} {'─'*5:>5} {'─'*5:>5} {'─'*5:>5}  {'─'*6}")

    all_passed = True
    for r in results:
        s = r["summary"]

        if not r["submitted"] or s is None:
            verdict    = fail("NO DATA")
            all_passed = False
            total_s = ok_s = fail_s = unk_s = "—"
        else:
            total_s = str(s.get("total",      0))
            ok_s    = str(s.get("successful", 0))
            fail_s  = str(s.get("failed",     0))
            unk_s   = str(s.get("unknown",    0) or 0)
            v       = batch_verdict(s, r.get("callback"))
            verdict = {"PASS": ok("PASS"), "UNKNOWN": warn("UNKNOWN — operator decision needed")}.get(v, fail("FAIL"))
            if v != "PASS":
                all_passed = False

        print(f"  {r['name']:<35} {total_s:>5} {ok_s:>5} {fail_s:>5} {unk_s:>5}  {verdict}")

    # Pods that restarted during the run don't fail it on their own (the batches are the
    # verdict), but they explain stuck or slow batches, so name them.
    restarted = get_k8s_error_pods(namespaces, pod_baseline) if pod_baseline is not None else None
    if restarted:
        print()
        print(warn("  Pods that restarted or are failing since the run started:"))
        for p in restarted:
            print(warn(f"    {p}"))

    print()
    if all_passed:
        print(ok(bold("  ALL SCENARIOS PASSED")))
    else:
        print(fail(bold("  ONE OR MORE SCENARIOS FAILED — see details above")))
    print()
    sys.exit(0 if all_passed else 1)


if __name__ == "__main__":
    main()
