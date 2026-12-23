#!/usr/bin/env python3
"""
Vouchers on Gazelle (GAZ-400): GovStack's voucher flow, run against PH-EE vouchers' own API.

Gazelle's vouchers pays from greenbank's payer (the vouchers CR's PAYER_*), whose bank authorizes each batch of
vouchers (connector-ams-mifosx, PHEE-411/PHEE-493). A payee is found through account-mapper, and a redeemed voucher
is paid through the switch to the payee's bank (PHEE-578). Callbacks go to Gazelle's source-BB stand-in.

The voucher's payee is registered in account-mapper first, for mobile money (01) with their MSISDN at bluebank:
vouchers looks payees up as mobile money, and an account number can't be paid at another bank (account numbers
repeat across banks, PHEE-578).

Checks:
  1. creating a voucher for a registered payee: the payer's bank authorizes it, and the source gets its serial
     number and secret;
  2. activating it: the source is told;
  3. redeeming it with payment: the source is told it succeeded, the payee's account at bluebank is credited with
     the voucher's amount and the payer's at greenbank debited;
  4. redeeming it again: refused, and the source is told;
  5. redeeming a voucher whose payee isn't registered: the source is told why, and the voucher can be used again;
  6. creating a voucher worth more than the payer's balance: the payer's bank declines the batch, and the source is
     told why, in JSON (PHEE-578).

Usage: verify-vouchers.py [--config config.ini] [--msisdn 0495822412] [--amount 3]
Exit code 0 when every check passes.
"""
import argparse
import importlib.util
import json
import subprocess
import sys
import time
import uuid
from pathlib import Path

import requests

_SCRIPT_DIR = Path(__file__).resolve().parent
VOUCHERS = "http://paymenthub-ee-vouchers:80"
STAND_IN = "http://gazelle-source-bb:8080"
REGISTERING_INSTITUTION = "greenbank"     # who registered Gazelle's payees in account-mapper
PAYER = ("greenbank", "0413356886")       # the vouchers CR's PAYER_TENANT and PAYER_IDENTIFIER
PAYEE_BANK = "bluebank"
UNREGISTERED = "0400000000"
DECLINED_AMOUNT = 100000000      # more than the payer holds, so its bank answers N


def _load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


_utils = _load("batch_utils", _SCRIPT_DIR / "batch_utils.py")


def in_cluster(method, url, headers=None, body=None):
    """(status, body) of an HTTP call made from bulk-processor's pod (vouchers and the stand-in have no ingress)."""
    cmd = ["kubectl", "-n", "paymenthub", "exec", "deploy/paymenthub-ee-bulk-processor", "-c", "paymenthub-ee-bulk-processor",
           "--", "curl", "-s", "-X", method, "-w", "\n%{http_code}", url]
    for name, value in (headers or {}).items():
        cmd += ["-H", f"{name}: {value}"]
    if body is not None:
        cmd += ["-H", "Content-Type: application/json", "-d", json.dumps(body)]
    out = subprocess.run(cmd, capture_output=True, text=True, timeout=60)
    text, _, status = out.stdout.rpartition("\n")
    return (int(status) if status.isdigit() else None), text


def callback_url(kind):
    return f"{STAND_IN}/vouchers/{kind}-{uuid.uuid4().hex[:12]}/callback"


def wait_for_callback(url, timeout=120):
    """The callback the stand-in received at url, as JSON ({"notJson": body} if it isn't), or None after the timeout."""
    deadline = time.time() + timeout
    while time.time() < deadline:
        status, body = in_cluster("GET", url)
        if status == 200 and body:
            try:
                return json.loads(body)
            except json.JSONDecodeError:
                return {"notJson": body}
        time.sleep(3)
    return None


def register_payee(functional_id, msisdn):
    """Registers the voucher's payee for mobile money at bluebank; True once account-mapper has it."""
    callback = callback_url("register")
    body = {"requestID": uuid.uuid4().hex[:12], "beneficiaries": [{"payeeIdentity": functional_id, "paymentModality": "01",
                                                                   "financialAddress": msisdn, "bankingInstitutionCode": PAYEE_BANK}]}
    status, _ = in_cluster("POST", "http://paymenthub-ee-account-mapper:80/beneficiary",
                           {"X-CallbackURL": callback, "X-Registering-Institution-ID": REGISTERING_INSTITUTION}, body)
    answer = wait_for_callback(callback, timeout=60) if status == 202 else None
    # a payee registered by an earlier run is a failed case of this registration, and still registered
    return answer is not None


def headers(callback):
    return {"X-CallbackURL": callback, "X-Registering-Institution-ID": REGISTERING_INSTITUTION, "X-Program-ID": "gazelle"}


def create_voucher(payee, amount):
    """Creates one voucher; returns (HTTP status, the source's callback or None)."""
    callback = callback_url("create")
    body = {"requestID": uuid.uuid4().hex[:12], "batchID": uuid.uuid4().hex[:12],
            "voucherInstructions": [{"instructionID": uuid.uuid4().hex[:16], "groupCode": "021", "currency": "USD",
                                     "amount": amount, "payeeFunctionalID": payee, "narration": "Gazelle voucher check"}]}
    status, _ = in_cluster("POST", f"{VOUCHERS}/vouchers", headers(callback), body)
    return status, (wait_for_callback(callback) if status == 202 else None)


def activate(serial):
    callback = callback_url("activate")
    body = {"requestID": uuid.uuid4().hex[:12], "batchID": uuid.uuid4().hex[:12],
            "voucherInstructions": [{"serialNumber": serial, "status": "02"}]}
    status, _ = in_cluster("PUT", f"{VOUCHERS}/vouchers?command=activate", headers(callback), body)
    return status, (wait_for_callback(callback) if status == 202 else None)


def redeem_and_pay(serial, secret, timeout=300):
    callback = callback_url("redeem")
    body = {"requestId": uuid.uuid4().hex[:12], "agentId": "gzagent001", "voucherSerialNumber": serial,
            "voucherSecretNumber": secret}
    status, _ = in_cluster("PUT", f"{VOUCHERS}/vouchers?command=redeemPay", headers(callback), body)
    return status, (wait_for_callback(callback, timeout) if status == 202 else None)


def voucher_status(serial):
    status, body = in_cluster("GET", f"{VOUCHERS}/vouchers/{serial}", {"X-Registering-Institution-ID": REGISTERING_INSTITUTION})
    return json.loads(body).get("status") if status == 200 else None


def balance(domain, tenant, mobile):
    """The client's first savings account balance in Fineract, or None."""
    base = f"http://mifos.{domain}/fineract-provider/api/v1"
    kwargs = {"headers": {"Fineract-Platform-TenantId": tenant}, "auth": ("mifos", "password"), "timeout": 30}
    clients = requests.get(f"{base}/clients", params={"limit": 200}, **kwargs).json().get("pageItems", [])
    client = next((c for c in clients if c.get("mobileNo") == mobile), None)
    if not client:
        return None
    accounts = requests.get(f"{base}/clients/{client['id']}/accounts", **kwargs).json().get("savingsAccounts", [])
    active = [a for a in accounts if a.get("status", {}).get("active")]
    return float(active[0].get("accountBalance", 0)) if active else None


def wait_for_balance(domain, tenant, mobile, want, timeout=120):
    deadline = time.time() + timeout
    got = balance(domain, tenant, mobile)
    while got != want and time.time() < deadline:
        time.sleep(5)
        got = balance(domain, tenant, mobile)
    return got


def created(label, payee, amount, checks):
    """Creates and activates a voucher; returns (serial, secret) or None."""
    status, callback = create_voucher(payee, amount)
    vouchers = (callback or {}).get("voucherInstructions") or []
    serial = vouchers[0].get("serialNumber") if vouchers else None
    secret = vouchers[0].get("voucherNumber") if vouchers else None
    checks.append((f"{label}: created, and the source gets its serial number and secret",
                   status == 202 and bool(serial) and bool(secret), (status, callback)))
    print(f"    {label}: create HTTP {status}, serial {serial}")
    if not serial:
        return None
    status, callback = activate(serial)
    checks.append((f"{label}: activated, and the source is told", status == 202 and callback is not None, (status, callback)))
    print(f"    {label}: activate HTTP {status}, voucher {voucher_status(serial)}")
    return serial, secret


def main():
    cfg = _utils.load_config(ARGS.config)
    domain = _utils.get_gazelle_domain(cfg)
    checks = []

    payee = f"VCH{ARGS.msisdn}"
    checks.append((f"the voucher payee {payee} is registered for mobile money at {PAYEE_BANK}",
                   register_payee(payee, ARGS.msisdn), None))
    voucher = created("registered payee", payee, ARGS.amount, checks)
    if voucher:
        serial, secret = voucher
        payer_before = balance(domain, *PAYER)
        payee_before = balance(domain, PAYEE_BANK, ARGS.msisdn)
        status, callback = redeem_and_pay(serial, secret)
        redeemed = (callback or {}).get("status") == "01"
        checks.append(("redeemed with payment: the source is told it succeeded", status == 202 and redeemed, (status, callback)))
        print(f"    redeem: HTTP {status}, callback {json.dumps(callback)[:200]}")
        if None not in (payer_before, payee_before):
            payee_after = wait_for_balance(domain, PAYEE_BANK, ARGS.msisdn, payee_before + ARGS.amount)
            payer_after = wait_for_balance(domain, *PAYER, payer_before - ARGS.amount)
            checks.append((f"the payee's account at {PAYEE_BANK} is credited {ARGS.amount}",
                           payee_after == payee_before + ARGS.amount, (payee_before, payee_after)))
            checks.append((f"the payer's account at {PAYER[0]} is debited {ARGS.amount}",
                           payer_after == payer_before - ARGS.amount, (payer_before, payer_after)))
        else:
            checks.append(("the payer's and payee's balances can be read", False, (payer_before, payee_before)))
        status, callback = redeem_and_pay(serial, secret, timeout=60)
        checks.append(("redeemed again: refused, and the source is told",
                       status == 202 and (callback or {}).get("status") == "00", (status, callback)))
        print(f"    redeem again: HTTP {status}, callback {json.dumps(callback)[:200]}")

    voucher = created("unregistered payee", UNREGISTERED, ARGS.amount, checks)
    if voucher:
        serial, secret = voucher
        status, callback = redeem_and_pay(serial, secret)
        checks.append(("unregistered payee: the source is told why",
                       status == 202 and (callback or {}).get("status") == "00"
                       and "isn't registered" in (callback or {}).get("message", ""), (status, callback)))
        print(f"    redeem: HTTP {status}, callback {json.dumps(callback)[:200]}")
        after = voucher_status(serial)
        checks.append(("unregistered payee: the voucher can be used again (ACTIVE, 02)", after == "02", after))

    status, callback = create_voucher(payee, DECLINED_AMOUNT)
    checks.append(("more than the payer's balance: the payer's bank declines the batch, and the source is told why",
                   status == 202 and (callback or {}).get("status") == "FAILED"
                   and "didn't authorize" in (callback or {}).get("reason", ""), (status, callback)))
    print(f"    declined create: HTTP {status}, callback {json.dumps(callback)[:200]}")

    failed = 0
    for name, passed, seen in checks:
        print(f"  {'✓' if passed else '✗'} {name}" + ("" if passed else f" (got {seen})"))
        failed += 0 if passed else 1
    print("ALL CHECKS PASSED" if failed == 0 else f"{failed} CHECK(S) FAILED")
    return 0 if failed == 0 else 1


if __name__ == "__main__":
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--config", default=str(_SCRIPT_DIR.parent.parent.parent / "config" / "config.ini"))
    ap.add_argument("--msisdn", default="0495822412", help="a bluebank customer's MSISDN: the voucher's payee")
    ap.add_argument("--amount", type=float, default=3.0)
    ARGS = ap.parse_args()
    sys.exit(main())
