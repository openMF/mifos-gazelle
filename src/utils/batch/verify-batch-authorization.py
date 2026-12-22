#!/usr/bin/env python3
"""
Batch authorization by the payer's bank (PHEE-493): GovStack Payments BB v3.0 §9.1.3 step 3, getAuthorization.

Gazelle's bulk-processor asks connector-ams-mifosx, which stands for the payer's bank, whether the payer's
Fineract account can fund a batch. Checks, against redbank's real customers:
  The funds check itself (POST /batches/{id}?command=authorize on connector-ams-mifosx; the Y/N answer is
  posted to Gazelle's source-BB stand-in and read back from it):
    1. a small amount in the account's currency: Y;
    2. more than the account holds: N, "Insufficient funds";
    3. another currency: N, naming both currencies;
    4. a payer the bank doesn't have: N;
    5. a tenant the bank doesn't have: N (Fineract reads it as no account; the path where the lookup itself
       fails is covered by connector-ams-mifosx's BatchAuthorizationRouteTest);
    6. a body that isn't JSON: 400.
  Through bulk-processor (authorization is on in Gazelle's bulk-processor CR):
    7. a batch for more than the payer holds is declined: nothing is paid, and the source is told;
    8. a batch whose rows name two payers is declined: nothing is paid, and the source is told.
A batch within the payer's balance being approved and paid is what verify-batches.py checks.

Usage: verify-batch-authorization.py [--config config.ini] [--tenant redbank]
Exit code 0 when every check passes.
"""
import argparse
import contextlib
import importlib.util
import io
import json
import subprocess
import sys
import tempfile
import uuid
from pathlib import Path

_SCRIPT_DIR = Path(__file__).resolve().parent
AMS = "http://paymenthub-ee-connector-ams-mifosx:80"


def _load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


_utils = _load("batch_utils", _SCRIPT_DIR / "batch_utils.py")
_submit = _load("submit_batch", _SCRIPT_DIR / "submit-batch.py")
_verify = _load("verify_batches", _SCRIPT_DIR / "verify-batches.py")
_rejections = _load("verify_govstack_rejections", _SCRIPT_DIR / "verify-govstack-rejections.py")


def authorize(tenant, payer, amount, currency, body=None):
    """Asks connector-ams-mifosx, from bulk-processor's pod, and returns (HTTP status, the Y/N answer or None)."""
    correlation_id = f"auth-{uuid.uuid4().hex[:12]}"
    payload = body if body is not None else json.dumps(
        {"payerIdentifierType": "MSISDN", "payerIdentifier": payer, "currency": currency, "amount": str(amount)})
    out = subprocess.run(
        ["kubectl", "-n", "paymenthub", "exec", "deploy/paymenthub-ee-bulk-processor", "-c", "paymenthub-ee-bulk-processor",
         "--", "curl", "-s", "-o", "/dev/null", "-w", "%{http_code}", "-X", "POST",
         f"{AMS}/batches/{uuid.uuid4()}?command=authorize",
         "-H", "Content-Type: application/json", "-H", f"X-Client-Correlation-ID: {correlation_id}",
         "-H", f"X-CallbackURL: {_verify.CALLBACK_URL.format(correlation_id)}", "-H", f"Platform-TenantId: {tenant}",
         "-d", payload], capture_output=True, text=True, timeout=60)
    status = int(out.stdout) if out.stdout.strip().isdigit() else None
    if status != 202:
        return status, None
    answer = _verify.wait_for_callback(correlation_id, timeout=60, poll_interval=3)
    return status, json.loads(answer) if answer else None


def submit(tenant, rows):
    """Submits a CLOSEDLOOP batch of (payer, payee, amount) rows; returns (batch id, correlation id) or (None, None)."""
    f = tempfile.NamedTemporaryFile("w", suffix=".csv", delete=False, newline="")
    f.write("id,request_id,payment_mode,payer_identifier_type,payer_identifier,payee_identifier_type,payee_identifier,amount,currency,note\n")
    for i, (payer, payee, amount) in enumerate(rows):
        f.write(f"{i},{uuid.uuid4()},CLOSEDLOOP,MSISDN,{payer},MSISDN,{payee},{amount},USD,batch authorization check\n")
    f.close()
    with contextlib.redirect_stderr(io.StringIO()), contextlib.redirect_stdout(io.StringIO()):
        response = _submit.run_submit(csv_file=f.name, config_path=ARGS.config, tenant=tenant, govstack=False,
                                      registering_institution=None, program=None, secret_key=_verify.DEFAULT_SECRET_KEY,
                                      debug=False, show_curl=False)
    Path(f.name).unlink(missing_ok=True)
    if not response:
        return None, None
    return response.get("PollingPath", "").rstrip("/").split("/")[-1], response.get("_correlationId")


def declined(domain, tenant, rows, label, checks):
    batch_id, correlation_id = submit(tenant, rows)
    if not batch_id:
        checks.append((f"{label}: the batch is accepted for processing", False, "not accepted"))
        return
    callback = _verify.wait_for_callback(correlation_id, timeout=180, poll_interval=5)
    transfers = _verify.fetch_batch_transfers(domain, batch_id, tenant) or []
    paid = [t.get("payeePartyId") for t in transfers if t.get("status") == "COMPLETED"]
    checks.append((f"{label}: nothing is paid", paid == [], paid))
    checks.append((f"{label}: the source is told", callback is not None, callback))
    print(f"    {label}: batch {batch_id}, callback {(callback or '')[:160]}")


def main():
    cfg = _utils.load_config(ARGS.config)
    _utils.set_ops_config(cfg)
    domain = _utils.get_gazelle_domain(cfg)
    customers = _rejections.own_customers(domain, ARGS.tenant)
    if len(customers) < 3:
        print(f"✗ {ARGS.tenant} needs a payer and at least two payees (run the data loader)")
        return 1
    payer, payees = customers[0], customers[1:3]
    checks = []

    def answer(label, args, status_want, verdict, reason_has=None):
        status, result = authorize(*args)
        got = (result or {}).get("status")
        reason = (result or {}).get("reason") or ""
        passed = status == status_want and got == verdict and (reason_has is None or reason_has.lower() in reason.lower())
        checks.append((label, passed, (status, result)))
        print(f"    {label}: HTTP {status}, {got} {reason!r}")

    answer("funds check: 10 USD is approved", (ARGS.tenant, payer, 10, "USD"), 202, "Y")
    answer("funds check: more than the account holds is declined", (ARGS.tenant, payer, 99999999, "USD"), 202, "N", "Insufficient funds")
    answer("funds check: another currency is declined", (ARGS.tenant, payer, 10, "KES"), 202, "N", "not KES")
    answer("funds check: a payer the bank doesn't have is declined", (ARGS.tenant, "0400000000", 10, "USD"), 202, "N")
    answer("funds check: an unknown tenant is declined", ("nosuchbank", payer, 10, "USD"), 202, "N", "no account")
    status, _ = authorize(ARGS.tenant, payer, 10, "USD", body="<authorize/>")
    checks.append(("funds check: a body that isn't JSON is refused (400)", status == 400, status))

    declined(domain, ARGS.tenant, [(payer, payees[0], 99999999), (payer, payees[1], 5)], "batch over the payer's balance", checks)
    declined(domain, ARGS.tenant, [(payer, payees[0], 5), (payees[1], payees[0], 5)], "batch with two payers", checks)

    failed = 0
    for name, passed, seen in checks:
        print(f"  {'✓' if passed else '✗'} {name}" + ("" if passed else f" (got {seen})"))
        failed += 0 if passed else 1
    print("ALL CHECKS PASSED" if failed == 0 else f"{failed} CHECK(S) FAILED")
    return 0 if failed == 0 else 1


if __name__ == "__main__":
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--config", default=str(_SCRIPT_DIR.parent.parent.parent / "config" / "config.ini"))
    ap.add_argument("--tenant", default="redbank")
    ARGS = ap.parse_args()
    sys.exit(main())
