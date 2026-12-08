#!/usr/bin/env python3
"""
GovStack failure path (GAZ-381): a batch with a payee the account mapper doesn't know.

Submits a GovStack batch for the closed-loop bank (redbank) that pays its own registered
customers plus one unregistered number, then checks what the GovStack spec asks for
(v3.0 §9.1.2-9.1.3):
  - the registered payees are paid and the batch finishes;
  - the unregistered payee is left out, no money moves for it, and the batch's figures count it
    as failed (3 transactions, 2 paid, 1 failed);
  - the source is told: the batch status push (received by Gazelle's source-BB stand-in)
    has numberOfFailedCases = 1 and failedAccountLookups naming that payee, with status RJCT
    and reason code AC03 (bulk-processor PHEE-542).

Usage: verify-govstack-rejections.py [--config config.ini] [--tenant redbank]
Exit code 0 when every check passes.
"""
import argparse
import contextlib
import csv
import importlib.util
import io
import json
import subprocess
import sys
import tempfile
import time
import uuid
from pathlib import Path

_SCRIPT_DIR = Path(__file__).resolve().parent
UNREGISTERED = "0423999999"


def _load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


_utils = _load("batch_utils", _SCRIPT_DIR / "batch_utils.py")
_submit = _load("submit_batch", _SCRIPT_DIR / "submit-batch.py")
_verify = _load("verify_batches", _SCRIPT_DIR / "verify-batches.py")
_programme = _load("programme_accounts", _SCRIPT_DIR.parent / "data-loading" / "programme_accounts.py")


def own_customers(domain, tenant):
    """The tenant's customers' numbers (not the programme's account): the first is the payer, the rest
    are payees."""
    import requests
    r = requests.get(f"http://mifos.{domain}/fineract-provider/api/v1/clients", params={"limit": 20},
                     headers={"Fineract-Platform-TenantId": tenant}, auth=("mifos", "password"), timeout=30)
    r.raise_for_status()
    return [c["mobileNo"] for c in r.json().get("pageItems", [])
            if c.get("mobileNo") and not _programme.is_programme_account(c["mobileNo"])]


def write_csv(payer, payees):
    rows = [["id", "request_id", "payment_mode", "payer_identifier_type", "payer_identifier",
             "payee_identifier_type", "payee_identifier", "amount", "currency", "note"]]
    for i, payee in enumerate(payees):
        rows.append([i, str(uuid.uuid4()), "CLOSEDLOOP", "MSISDN", payer, "MSISDN", payee, 5, "USD",
                     "unregistered payee" if payee == UNREGISTERED else "registered payee"])
    f = tempfile.NamedTemporaryFile("w", suffix=".csv", delete=False, newline="")
    csv.writer(f).writerows(rows)
    f.close()
    return Path(f.name)


def stand_in_callback(correlation_id, timeout=120):
    """The batch status push the source-BB stand-in received, or None."""
    deadline = time.time() + timeout
    while time.time() < deadline:
        out = subprocess.run(["kubectl", "-n", "paymenthub", "exec", "deploy/gazelle-source-bb", "--", "curl", "-s", "-f",
                              f"http://localhost:8080/batches/{correlation_id}/callback"], capture_output=True, text=True)
        if out.returncode == 0 and out.stdout.strip():
            return json.loads(out.stdout)
        time.sleep(5)
    return None


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--config", default=str(_SCRIPT_DIR.parent.parent.parent / "config" / "config.ini"))
    ap.add_argument("--tenant", default="redbank")
    args = ap.parse_args()

    cfg = _utils.load_config(args.config)
    _utils.set_ops_config(cfg)
    domain = _utils.get_gazelle_domain(cfg)
    customers = own_customers(domain, args.tenant)
    if len(customers) < 3:
        print(f"✗ {args.tenant} needs a payer and at least two payees (run the data loader)")
        return 1
    payer, registered = customers[0], customers[1:3]
    csv_path = write_csv(payer, [registered[0], UNREGISTERED, registered[1]])

    with contextlib.redirect_stderr(io.StringIO()):
        response = _submit.run_submit(csv_file=str(csv_path), config_path=args.config, tenant=args.tenant, govstack=True,
                                      registering_institution=args.tenant, program=None,
                                      secret_key=_verify.DEFAULT_SECRET_KEY, debug=False, show_curl=False)
    csv_path.unlink(missing_ok=True)
    if not response:
        print("✗ the batch was not accepted")
        return 1
    batch_id = response.get("PollingPath", "").rstrip("/").split("/")[-1]
    correlation_id = response.get("_correlationId")
    print(f"Batch {batch_id} (payer {payer}; payees {registered[0]}, {UNREGISTERED} (unregistered), {registered[1]})")

    summary = _verify.wait_for_batch(domain, batch_id, args.tenant)
    checks = []
    figures = {k: (summary or {}).get(k) for k in ("total", "successful", "failed", "ongoing")}
    checks.append(("the batch finishes (nothing ongoing)", figures["ongoing"] == 0, figures))
    checks.append(("the two registered payees are paid", figures["successful"] == 2, figures))
    # bulk-processor PHEE-542 + importer PHEE-542 + bff PHEE-542: the left-out payee is a failed transaction of the batch.
    # The bff calls a batch with any failed transaction "Failed" (it has no partly-completed status).
    checks.append(("the left-out payee counts as failed in the batch's figures",
                   (figures["total"], figures["failed"]) == (3, 1), figures))
    transfers = _verify.fetch_batch_transfers(domain, batch_id, args.tenant) or []
    paid_to = sorted(t.get("payeePartyId") for t in transfers if t.get("status") == "COMPLETED")
    checks.append(("no transfer to the unregistered payee", UNREGISTERED not in paid_to, paid_to))

    callback = stand_in_callback(correlation_id) if correlation_id else None
    rejected = (callback or {}).get("failedAccountLookups") or []
    checks.append(("the source is told one payee was left out", (callback or {}).get("numberOfFailedCases") == 1,
                   (callback or {}).get("numberOfFailedCases")))
    first = rejected[0] if rejected else {}
    checks.append(("the left-out payee is the unregistered one", first.get("payeeFunctionalID") == UNREGISTERED,
                   first.get("payeeFunctionalID")))
    checks.append(("with status RJCT and reason AC03", (first.get("status"), first.get("reasonCode")) == ("RJCT", "AC03"),
                   (first.get("status"), first.get("reasonCode"))))

    failed = 0
    for name, passed, seen in checks:
        print(f"  {'✓' if passed else '✗'} {name}" + ("" if passed else f" (got {seen})"))
        failed += 0 if passed else 1
    print("ALL CHECKS PASSED" if failed == 0 else f"{failed} CHECK(S) FAILED")
    return 0 if failed == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
