"""The catalogue of Gazelle's payment-flow checks, shared by verify-payment-flows.py and the Gazelle console.

Each check is one existing script, run as it is: this module only names them, says what each proves, and reads
their output. A check passes when its script exits 0.
"""

import os
import re
import signal
import subprocess
import sys
from dataclasses import dataclass, field

UTILS = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))   # src/utils
ROOT = os.path.dirname(os.path.dirname(UTILS))
# The scripts need the project's virtualenv (requests): use it, whichever Python started this
_VENV = os.path.join(ROOT, ".venv", "bin", "python")
PYTHON = _VENV if os.path.exists(_VENV) else os.path.abspath(sys.executable)

ANSI = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
# The lines the scripts print for each check they make: "  ✓ name", "  ✗ name (got ...)", "  ? name"
CHECK_LINE = re.compile(r"^\s+([✓✗?])\s+(.*)$")
# verify-endpoints.sh's lines: "  [PASS] label   HTTP 200"
BRACKET_LINE = re.compile(r"^\s*\[(PASS|FAIL|WARN)\]\s+(.*?)\s*$")


@dataclass
class Check:
    key: str
    title: str
    proves: str
    argv: list
    minutes: int                      # a typical run, for the report and the console
    group: str = "payments"
    optional: bool = False            # left out of a full run unless asked for
    # Options the console can set: name -> {"label", "flag", "default", and "choices" (a list), "pattern" (a regex)
    # or "bool" (the flag alone, when ticked)}
    params: dict = field(default_factory=dict)


def AMOUNT(flag, default):
    return {"label": "Amount (USD, 1-99)", "flag": flag, "pattern": r"[1-9][0-9]?", "default": default}


def _py(script, *args):
    return [PYTHON, os.path.join(UTILS, "batch", script), *args]


def _sh(script, *args):
    return ["bash", os.path.join(UTILS, script), *args]


CHECKS = [
    Check("endpoints", "Endpoints answer",
          "Gazelle's main endpoints answer (a critical one that gives a 5xx or no answer fails); the consoles refuse a "
          "request without their login; the internal services are up and have no ingress.",
          _sh("test-scripts/verify-endpoints.sh"), 1, group="cluster"),
    Check("payment-interop", "Single payment through the switch",
          "greenbank pays a bluebank customer through Mojaloop vNext: the payer's Fineract account is debited and "
          "the payee's credited.",
          _sh("make-payment.sh", "-t", "greenbank", "-d", "bluebank", "-v"), 1,
          params={"amount": AMOUNT("-a", "3")}),
    Check("payment-onus", "Single payment on-us (closed loop)",
          "redbank pays its own customer without the switch: both accounts at redbank change.",
          _sh("make-payment.sh", "-t", "redbank", "-d", "redbank", "-v"), 1,
          params={"amount": AMOUNT("-a", "2")}),
    Check("batches", "Batch payments (5 scenarios)",
          "Mojaloop and closed-loop batches, GovStack and not, are authorized, paid and reported back to the source; "
          "account-mapper's GovStack data is read back first.",
          _py("verify-batches.py", "--no-transfers"), 3),
    Check("batch-authorization", "Batch authorization by the payer's bank",
          "The payer's bank approves a batch it can fund and declines one it can't (funds, currency, unknown payer "
          "or tenant), and a declined batch pays nothing.",
          _py("verify-batch-authorization.py"), 1),
    Check("govstack-rejections", "GovStack: unknown payee",
          "A payee the account mapper doesn't know is left out, the rest are paid, and the source is told why "
          "(RJCT, AC03).",
          _py("verify-govstack-rejections.py"), 1),
    Check("prepayment-validation", "GovStack: prepayment validation",
          "Payment Hub says which rows of a batch it would refuse, and why, without paying anything.",
          _py("verify-prepayment-validation.py"), 1),
    Check("vouchers", "Vouchers",
          "A voucher is created (the payer's bank authorizes it), activated, redeemed and paid to the payee's bank; "
          "a second redemption, an unregistered payee and an unaffordable voucher are refused with a reason.",
          _py("verify-vouchers.py"), 1,
          params={"amount": AMOUNT("--amount", "3")}),
    Check("e2e", "Payment Hub e2e suite (@gov)",
          "The paymenthub-ee-e2e-tests Cucumber suite, run in the cluster; 80 of its 110 scenarios are expected to "
          "pass on Gazelle 2.1.0 (docs/BULK.md lists the 30 that don't, and why). Exits non-zero while any fail.",
          _sh("test-scripts/run-e2e-suite.sh"), 12, group="suite", optional=True),
]

BY_KEY = {c.key: c for c in CHECKS}

BATCH_CSVS = sorted(f for f in os.listdir(os.path.join(UTILS, "batch")) if f.endswith(".csv"))

# Things a user does rather than checks: the console offers them, verify-payment-flows.py doesn't run them
ACTIONS = [
    Check("make-payment", "Make a payment",
          "Sends one payment from the payer bank's first customer to the payee bank's first customer, then checks "
          "both Fineract accounts. A bank paying its own customer (redbank to redbank) is on-us; the others go "
          "through the switch.",
          _sh("make-payment.sh", "-v"), 1, group="actions",
          params={"payer": {"label": "Payer bank (Platform-TenantId)", "flag": "-t",
                            "choices": ["greenbank", "bluebank", "redbank"], "default": "greenbank"},
                  "payee": {"label": "Payee bank (X-PayeeDFSP-ID)", "flag": "-d",
                            "choices": ["bluebank", "greenbank", "redbank"], "default": "bluebank"},
                  "amount": AMOUNT("-a", "5")}),
    Check("submit-batch", "Submit a batch",
          "Sends a batch CSV to bulk-processor with fresh request IDs, and prints its batch ID; follow it under "
          "Recent activity, in the Ops UI, or in Zeebe Operate. The decision table in docs/BULK.md says which tenant "
          "and mode suit which file.",
          [PYTHON, os.path.join(UTILS, "batch", "submit-batch.py")], 1, group="actions",
          params={"csv": {"label": "Batch file", "flag": "-f", "choices": BATCH_CSVS,
                          "default": BATCH_CSVS[0] if BATCH_CSVS else ""},
                  "tenant": {"label": "Payer tenant", "flag": "-t", "choices": ["greenbank", "redbank", "bluebank"],
                             "default": "greenbank"},
                  "govstack": {"label": "GovStack mode (payees looked up in the account mapper)", "flag": "-g",
                               "bool": True, "default": False}}),
]

ALL = {c.key: c for c in CHECKS + ACTIONS}


def installed(check):
    """Whether the check's script is in this Gazelle: some come with other changes (vouchers, batch authorization),
    so a Gazelle without them skips those checks rather than failing them."""
    return len(check.argv) > 1 and os.path.isfile(check.argv[1])


def argv_for(check, values=None):
    """The check's command line, with any console-set options. A value outside its choices or pattern is refused,
    so nothing a browser sends reaches a command line unchecked."""
    argv = list(check.argv)
    for name, spec in check.params.items():
        raw = (values or {}).get(name, spec["default"])
        if spec.get("bool"):
            if raw in (True, "true", "on", "1"):
                argv.append(spec["flag"])
            continue
        value = str(raw if raw not in (None, "") else spec["default"])
        allowed = value in spec["choices"] if "choices" in spec else re.fullmatch(spec["pattern"], value)
        if not allowed:
            raise ValueError(f"{check.title}: {spec['label']} can't be {value!r}")
        argv += [spec["flag"], value]
    return argv


def plain(line):
    return ANSI.sub("", line).rstrip("\r\n")


def check_items(lines):
    """The individual checks a script reported: [(passed True/False/None, text)], None for '?' (undecided)."""
    items = []
    for line in lines:
        m = BRACKET_LINE.match(plain(line))
        if m:
            items.append(({"PASS": True, "FAIL": False}.get(m.group(1)), re.sub(r"\s{2,}", " ", m.group(2))))
            continue
        m = CHECK_LINE.match(plain(line))
        if m:
            mark = m.group(1)
            items.append(({"✓": True, "✗": False}.get(mark), m.group(2).strip()))
    return items


def spawn(argv):
    """Start a check's script. Its output is unbuffered (a Python script's stdout to a pipe would otherwise arrive
    in 8 KB blocks), and it runs in its own process group, so stop() also ends what it started (curl, kubectl, a
    verify script under verify-payment-flows.py)."""
    return subprocess.Popen(argv, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                            cwd=(os.path.dirname(argv[1]) or None) if len(argv) > 1 else None, start_new_session=True,
                            env={**os.environ, "TERM": "dumb", "PYTHONUNBUFFERED": "1"})


def lines_of(proc):
    """The script's output, line by line, as text: bytes that aren't UTF-8 are replaced, not fatal, and a line
    redrawn with carriage returns (a progress counter) is reported as it ended."""
    for raw in proc.stdout:
        text = raw.decode("utf-8", errors="replace").rstrip("\r\n")
        yield text.rsplit("\r", 1)[-1]


def stop(proc):
    """End a script and everything it started."""
    try:
        os.killpg(proc.pid, signal.SIGTERM)
    except ProcessLookupError:
        pass
