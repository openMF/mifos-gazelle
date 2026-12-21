#!/usr/bin/env python3
"""
Prepayment validation (PHEE-491): GovStack Payments BB v3.0 §9.1.2, "pre-validation of accounts prior
to bulk disbursement".

Sends batches to bulk-processor's POST /batchtransactions/validation, which takes what
POST /batchtransactions takes and answers which payment instructions paying them would refuse,
without paying anything. Checks, against this Gazelle's real banks and account mapper:
  1. redbank's own CLOSEDLOOP batch: a payee with no account at redbank fails AC01, a negative
     amount fails AM12, the registered payees pass;
  2. the same as a GovStack batch: the payee the account mapper doesn't know fails AC03;
  3. greenbank's SocialWelfare programme paying redbank's payees more than the programme account
     at redbank holds: every row fails AM04;
  4. a MOJALOOP batch: nothing fails, every row is counted as unchecked (the switch checks the
     payee only when it's paid);
  5. a request with no tenant is refused (400);
  6. validating starts no batch.

Usage: verify-prepayment-validation.py [--config config.ini]
Exit code 0 when every check passes.
"""
import argparse
import csv
import importlib.util
import io
import subprocess
import sys
import uuid
from pathlib import Path

import requests
import urllib3

urllib3.disable_warnings(urllib3.exceptions.InsecureRequestWarning)

_SCRIPT_DIR = Path(__file__).resolve().parent
UNREGISTERED = "0423999999"
MOJALOOP_CSV = _SCRIPT_DIR / "bulk-gazelle-mojaloop-4.csv"


def _load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


_utils = _load("batch_utils", _SCRIPT_DIR / "batch_utils.py")
_rejections = _load("verify_govstack_rejections", _SCRIPT_DIR / "verify-govstack-rejections.py")

HEADER = ["id", "request_id", "payment_mode", "payer_identifier_type", "payer_identifier",
          "payee_identifier_type", "payee_identifier", "amount", "currency", "note"]


def csv_text(rows):
    out = io.StringIO()
    writer = csv.writer(out)
    writer.writerow(HEADER)
    for i, (mode, payer, payee, amount) in enumerate(rows):
        writer.writerow([i, str(uuid.uuid4()), mode, "MSISDN", payer, "MSISDN", payee, amount, "USD", "prepayment validation"])
    return out.getvalue()


def validate(domain, csv_body, tenant, institution=None, program=None):
    headers = {"X-CorrelationID": f"pv-{uuid.uuid4().hex[:12]}"}
    if tenant:
        headers["Platform-TenantId"] = tenant
    if institution:
        headers["X-Registering-Institution-ID"] = institution
    if program:
        headers["X-Program-ID"] = program
    r = requests.post(f"https://bulk-processor.{domain}/batchtransactions/validation", headers=headers,
                      files={"data": ("instructions.csv", csv_body, "text/csv")}, verify=False, timeout=240)
    try:
        return r.status_code, r.json()
    except ValueError:
        return r.status_code, {"raw": r.text[:300]}


def failures(result):
    """{payee or instruction: reason code} of the failed instructions."""
    return [(f.get("payeeFunctionalID"), f.get("reasonCode")) for f in result.get("failedInstructions") or []]


def batch_count():
    """Batches across the three tenants, from the operations database; None if it can't be read."""
    sql = "select (select count(*) from greenbank.batches)+(select count(*) from bluebank.batches)+(select count(*) from redbank.batches)"
    out = subprocess.run(["kubectl", "-n", "paymenthub", "exec", "operationsmysql-0", "--", "sh", "-c",
                          f"mysql -uroot -p\"$MYSQL_ROOT_PASSWORD\" -N -e '{sql}'"], capture_output=True, text=True)
    try:
        return int(out.stdout.strip().splitlines()[-1])
    except (ValueError, IndexError):
        return None


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--config", default=str(_SCRIPT_DIR.parent.parent.parent / "config" / "config.ini"))
    args = ap.parse_args()

    cfg = _utils.load_config(args.config)
    domain = _utils.get_gazelle_domain(cfg)
    customers = _rejections.own_customers(domain, "redbank")
    if len(customers) < 3:
        print("✗ redbank needs a payer and at least two payees (run the data loader)")
        return 1
    payer, good = customers[0], customers[1:3]
    before = batch_count()
    checks = []

    # 1. redbank's own CLOSEDLOOP batch
    status, result = validate(domain, csv_text([("CLOSEDLOOP", payer, good[0], 5), ("CLOSEDLOOP", payer, UNREGISTERED, 5),
                                                ("CLOSEDLOOP", payer, good[1], -5)]), "redbank")
    found = failures(result)
    checks.append(("closedloop: 200 with 3 instructions, 2 failed", (status, result.get("numberOfInstructions"),
                   result.get("numberOfFailedCases")) == (200, 3, 2), (status, result)))
    checks.append(("closedloop: the payee with no account at redbank fails AC01", (UNREGISTERED, "AC01") in found, found))
    checks.append(("closedloop: the negative amount fails AM12", (good[1], "AM12") in found, found))
    checks.append(("closedloop: the payee with an account passes", all(p != good[0] for p, _ in found), found))

    # 2. the same as a GovStack batch: the account mapper is asked first
    status, result = validate(domain, csv_text([("CLOSEDLOOP", payer, good[0], 5), ("CLOSEDLOOP", payer, UNREGISTERED, 5)]),
                              "redbank", institution="redbank")
    found = failures(result)
    checks.append(("govstack: the payee the account mapper doesn't know fails AC03",
                   (status, found) == (200, [(UNREGISTERED, "AC03")]), (status, found)))

    # 3. the programme can't fund it at redbank
    programme_csv = csv_text([("CLOSEDLOOP", payer, good[0], 99999999), ("CLOSEDLOOP", payer, good[1], 5)])
    status, result = validate(domain, programme_csv, "greenbank", institution="greenbank", program="SocialWelfare")
    found = failures(result)
    checks.append(("programme: every row fails AM04 when the programme account at redbank can't fund them",
                   status == 200 and len(found) == 2 and all(code == "AM04" for _, code in found), (status, found)))

    # 4. MOJALOOP: checked by the switch when paid, so reported as unchecked
    status, result = validate(domain, MOJALOOP_CSV.read_text(), "greenbank")
    checks.append(("mojaloop: nothing fails and all 4 rows are unchecked",
                   (status, result.get("numberOfFailedCases"), result.get("numberOfUncheckedCases")) == (200, 0, 4),
                   (status, result)))

    # 5. no tenant
    status, _ = validate(domain, MOJALOOP_CSV.read_text(), None)
    checks.append(("a request with no tenant is refused", status == 400, status))

    # 6. nothing was started
    after = batch_count()
    checks.append(("validating started no batch", before is not None and after == before, (before, after)))

    failed = 0
    for name, passed, seen in checks:
        print(f"  {'✓' if passed else '✗'} {name}" + ("" if passed else f" (got {seen})"))
        failed += 0 if passed else 1
    print("ALL CHECKS PASSED" if failed == 0 else f"{failed} CHECK(S) FAILED")
    return 0 if failed == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
