#!/usr/bin/env python3
"""gazelle-console.py: a local web page for a running Gazelle (GAZ-380).

One page that:
  - links every console Gazelle deployed (Ops UI, Zeebe Operate, vNext admin, MifosX, Kibana ...), read from the
    cluster's ingresses, with the documented demo login for each;
  - shows whether each namespace's pods are ready;
  - runs Gazelle's own scripts: a payment (make-payment.sh), a batch (submit-batch.py), and the payment-flow checks
    (verify-batches.py, verify-vouchers.py ... or all of them, verify-payment-flows.py), streaming their output and
    ticking off each check as the script reports it;
  - shows recent transfers, batches and vouchers from Payment Hub's databases as they happen, each linked to its
    workflow in Zeebe Operate.

Nothing here is simulated: every figure comes from the cluster, and every action is one of the scripts in
src/utils, run as it would be from a terminal (the page shows the exact command). Scripts run one at a time,
because they share the demo customers' balances.

The server listens on 127.0.0.1 only (anyone who can reach it can move demo money), needs only Python 3 and kubectl,
and is optional: nothing else in Gazelle uses it.

Usage:  src/utils/console/gazelle-console.py [--port 8099] [--open]
"""

import argparse
import configparser
import datetime
import json
import os
import subprocess
import sys
import threading
import time
import uuid
import webbrowser
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

HERE = os.path.dirname(os.path.abspath(__file__))
UTILS = os.path.dirname(HERE)
ROOT = os.path.dirname(os.path.dirname(UTILS))
sys.path.insert(0, os.path.join(UTILS, "batch"))
from flow_checks import ACTIONS, ALL, CHECKS, PYTHON, argv_for, check_items, plain  # noqa: E402

LOG_DIR = "/tmp/gazelle-console"
PH_NS = "paymenthub"
TENANTS = ["greenbank", "bluebank", "redbank"]

# What each ingress host is, keyed by the host's first label. The logins are the demo ones docs/MIFOS-GAZELLE-README.md
# documents; "console login" is the NGINX basic auth in front of the consoles that show or change payment data.
CONSOLE_LOGIN = "console login (admin; password: see below)"
SITES = {
    "ops": ("Payment Hub Operations UI", "Payment Hub", "Transfers, batches and vouchers, per tenant",
            "mifos / password, then pick the tenant", True),
    "zeebe-operate": ("Zeebe Operate", "Payment Hub", "Each payment's workflow, step by step",
                      f"{CONSOLE_LOGIN}, then demo / demo", True),
    "kibana": ("Kibana", "Payment Hub", "Payment dashboards and logs", CONSOLE_LOGIN, True),
    "minio-console": ("MinIO console", "Payment Hub", "Batch files and their results",
                      f"{CONSOLE_LOGIN}, then root / password", True),
    "mifos": ("MifosX web client", "MifosX", "The banks' customers, accounts and transactions",
              "mifos / password, tenant greenbank, bluebank or redbank", True),
    "vnextadmin": ("Mojaloop vNext admin UI", "Mojaloop vNext", "The switch: participants, quotes and transfers",
                   "admin / superMegaPass", True),
    "redpanda-console": ("Redpanda console", "Infrastructure", "Kafka topics and messages", CONSOLE_LOGIN, True),
    "mongoexpress": ("Mongo Express", "Infrastructure", "vNext's MongoDB", CONSOLE_LOGIN, True),
    "keycloak-ops": ("Keycloak", "Infrastructure", "Logins for the Ops UI and the Payment Hub API", "", True),
    "elasticsearch": ("Elasticsearch", "Infrastructure", "API", CONSOLE_LOGIN, False),
    "ops-bk": ("Payment Hub API (bff)", "Payment Hub", "API behind the Ops UI", "", False),
    "channel": ("Payment Hub channel API", "Payment Hub", "API: payments in", "", False),
    "bulk-processor": ("Payment Hub bulk API", "Payment Hub", "API: batches in", "", False),
    "fspiop": ("Mojaloop FSPIOP API", "Mojaloop vNext", "API between banks and the switch", "", False),
    "credit-bureau": ("MifosX credit bureau", "MifosX", "API", "", False),
    "loan-module": ("MifosX loan module", "MifosX", "API", "", False),
    "message-gateway": ("MifosX message gateway", "MifosX", "API", "", False),
    "workflow": ("MifosX workflow", "MifosX", "API", "", False),
}


def kubectl(*args, timeout=20):
    r = subprocess.run(["kubectl", *args], capture_output=True, text=True, timeout=timeout)
    if r.returncode != 0:
        raise RuntimeError(r.stderr.strip() or f"kubectl {' '.join(args)} failed")
    return r.stdout


def domain():
    cfg = configparser.ConfigParser(strict=False, interpolation=None)
    cfg.read(os.path.join(ROOT, "config", "config.ini"))
    return cfg.get("general", "GAZELLE_DOMAIN", fallback="mifos.gazelle.test").strip()


def sites():
    seen, out = set(), []
    for ing in json.loads(kubectl("get", "ingress", "-A", "-o", "json"))["items"]:
        for rule in ing["spec"].get("rules", []):
            host = rule.get("host")
            if not host or host in seen:
                continue
            seen.add(host)
            title, group, what, login, ui = SITES.get(host.split(".")[0],
                                                     (host.split(".")[0], "Other", "", "", False))
            tls = any(host in t.get("hosts", []) for t in ing["spec"].get("tls", []))
            out.append({"url": f"{'https' if tls or ui else 'http'}://{host}", "host": host, "title": title,
                        "group": group, "what": what, "login": login, "ui": ui,
                        "namespace": ing["metadata"]["namespace"]})
    order = ["Payment Hub", "MifosX", "Mojaloop vNext", "Infrastructure", "Other"]
    return sorted(out, key=lambda s: (not s["ui"], order.index(s["group"]) if s["group"] in order else 9, s["title"]))


def pods():
    by_ns = {}
    for p in json.loads(kubectl("get", "pods", "-A", "-o", "json"))["items"]:
        ns, phase = p["metadata"]["namespace"], p["status"].get("phase")
        if ns in ("kube-system", "kube-public", "kube-node-lease") or phase == "Succeeded":
            continue
        statuses = p["status"].get("containerStatuses", [])
        ready = phase == "Running" and statuses and all(c.get("ready") for c in statuses)
        n = by_ns.setdefault(ns, {"namespace": ns, "ready": 0, "total": 0, "notReady": []})
        n["total"] += 1
        if ready:
            n["ready"] += 1
        else:
            why = next((c["state"][k].get("reason", k) for c in statuses for k in ("waiting", "terminated")
                        if k in c.get("state", {})), phase)
            n["notReady"].append(f"{p['metadata']['name']} ({why})")
    return sorted(by_ns.values(), key=lambda n: n["namespace"])


def mysql(sql):
    """Rows of a query run in Payment Hub's operations MySQL, as lists of strings."""
    out = kubectl("exec", "-n", PH_NS, "operationsmysql-0", "--", "sh", "-c",
                  f"mysql -uroot -p\"$MYSQL_ROOT_PASSWORD\" -B -N -e \"{sql}\" 2>/dev/null")
    return [line.split("\t") for line in out.splitlines() if line]


def activity():
    """The latest transfers and batches of each tenant, and the latest vouchers, newest first."""
    transfers, batches = [], []
    for t in TENANTS:
        for r in mysql(f"SELECT TRANSACTION_ID, STATUS, AMOUNT, CURRENCY, PAYER_DFSP_ID, PAYER_PARTY_ID, PAYEE_DFSP_ID, "
                       f"PAYEE_PARTY_ID, DIRECTION, STARTED_AT, COMPLETED_AT, WORKFLOW_INSTANCE_KEY, BATCH_ID, "
                       f"ERROR_INFORMATION FROM {t}.transfers ORDER BY ID DESC LIMIT 8"):
            transfers.append(dict(zip(["transactionId", "status", "amount", "currency", "payerBank", "payer",
                                       "payeeBank", "payee", "direction", "started", "completed", "workflow",
                                       "batchId", "error"], r), tenant=t))
        for r in mysql(f"SELECT BATCH_ID, REQUEST_ID, PAYMENT_MODE, TOTAL_TRANSACTIONS, COMPLETED, FAILED, ONGOING, "
                       f"TOTAL_AMOUNT, CURRENCY, STARTED_AT, COMPLETED_AT, WORKFLOW_INSTANCE_KEY, NOTE, "
                       f"REGISTERING_INSTITUTION_ID FROM {t}.batches WHERE SUB_BATCH_ID IS NULL "
                       f"ORDER BY ID DESC LIMIT 5"):
            batches.append(dict(zip(["batchId", "requestId", "mode", "total", "completed", "failed", "ongoing",
                                     "amount", "currency", "started", "completed_at", "workflow", "note",
                                     "institution"], r), tenant=t))
    vouchers = [dict(zip(["serial", "amount", "currency", "status", "created", "payee", "batchId"], r))
                for r in mysql("SELECT serial_no, amount, currency, status, created_date, payee_functional_id, "
                               "batch_id FROM voucher_management.vouchers ORDER BY id DESC LIMIT 8")]
    names = {"01": "INACTIVE", "02": "ACTIVE", "03": "CANCELLED", "04": "EXPIRED", "05": "UTILIZED",
             "06": "SUSPENDED", "07": "ERROR"}
    for v in vouchers:
        v["status"] = names.get(v["status"], v["status"])
    key = lambda r: r.get("started") or r.get("created") or ""
    return {"transfers": sorted(transfers, key=key, reverse=True)[:15],
            "batches": sorted(batches, key=key, reverse=True)[:10], "vouchers": vouchers}


# ---------------------------------------------------------------------------------------------- jobs

class Job:
    def __init__(self, item, argv):
        self.id, self.key, self.title, self.argv = uuid.uuid4().hex[:8], item.key, item.title, argv
        self.lines, self.code, self.proc = [], None, None
        self.started, self.ended = time.time(), None
        os.makedirs(LOG_DIR, exist_ok=True)
        self.log = os.path.join(LOG_DIR, f"{datetime.datetime.now():%Y%m%d-%H%M%S}-{self.key}.log")

    def run(self):
        with open(self.log, "w") as log:
            log.write("$ " + " ".join(self.argv) + "\n\n")
            try:
                self.proc = subprocess.Popen(self.argv, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                             stdin=subprocess.DEVNULL, text=True, bufsize=1,
                                             cwd=os.path.dirname(self.argv[1]), env={**os.environ, "TERM": "dumb"})
                for line in self.proc.stdout:
                    line = plain(line)
                    self.lines.append(line)
                    log.write(line + "\n")
                    log.flush()
                self.code = self.proc.wait()
            except OSError as e:
                self.lines.append(f"Couldn't start the script: {e}")
                self.code = 127
        self.ended = time.time()

    def view(self, since=0):
        return {"id": self.id, "key": self.key, "title": self.title, "command": " ".join(self.argv),
                "lines": self.lines[since:], "next": len(self.lines), "code": self.code, "log": self.log,
                "running": self.code is None, "started": self.started, "ended": self.ended,
                "checks": [{"passed": ok, "text": text} for ok, text in check_items(self.lines)]}


JOBS, LOCK = [], threading.Lock()
RUN_ALL = type("RunAll", (), {"key": "all", "title": "All payment-flow checks"})()


def current():
    return next((j for j in JOBS if j.code is None), None)


def start(key, values):
    if key == "all":
        argv = [PYTHON, os.path.join(UTILS, "batch", "verify-payment-flows.py"),
                "--out", os.path.join(LOG_DIR, f"verify-{datetime.datetime.now():%Y%m%d-%H%M%S}")]
        if values.get("e2e") in (True, "true", "on"):
            argv.append("--e2e")
        item = RUN_ALL
    elif key in ALL:
        item = ALL[key]
        argv = argv_for(item, values)
    else:
        raise ValueError(f"no such action: {key}")
    with LOCK:
        busy = current()
        if busy:
            raise RuntimeError(f"{busy.title} is still running: wait for it, or stop it")
        job = Job(item, argv)
        JOBS.append(job)
    threading.Thread(target=job.run, daemon=True).start()
    return job


# ---------------------------------------------------------------------------------------------- HTTP

def catalogue():
    def one(c):
        return {"key": c.key, "title": c.title, "proves": c.proves, "minutes": c.minutes, "group": c.group,
                "optional": c.optional, "params": c.params}
    return {"checks": [one(c) for c in CHECKS], "actions": [one(c) for c in ACTIONS], "domain": domain()}


class Handler(BaseHTTPRequestHandler):
    server_version = "GazelleConsole"

    def log_message(self, fmt, *args):   # quiet: the page polls every few seconds
        pass

    def send(self, status, body, ctype="application/json"):
        data = body if isinstance(body, bytes) else json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(data)

    def guarded(self, fn):
        try:
            self.send(200, fn())
        except ValueError as e:
            self.send(400, {"error": str(e)})
        except RuntimeError as e:
            self.send(409 if "still running" in str(e) else 502, {"error": str(e)})
        except (subprocess.TimeoutExpired, OSError) as e:
            self.send(502, {"error": f"couldn't reach the cluster: {e}"})

    def local(self):
        """Only a page served from this console may use it: a Host other than 127.0.0.1 / localhost is a page
        elsewhere that pointed its own name at this machine (DNS rebinding)."""
        host = (self.headers.get("Host") or "").rsplit(":", 1)[0]
        if host in ("127.0.0.1", "localhost"):
            return True
        self.send(403, {"error": "open the console at http://127.0.0.1"})
        return False

    def do_GET(self):
        if not self.local():
            return
        url = urlparse(self.path)
        q = parse_qs(url.query)
        if url.path in ("/", "/index.html"):
            with open(os.path.join(HERE, "index.html"), "rb") as f:
                return self.send(200, f.read(), "text/html; charset=utf-8")
        routes = {
            "/api/catalogue": catalogue,
            "/api/sites": sites,
            "/api/pods": pods,
            "/api/activity": activity,
            "/api/jobs": lambda: [j.view(len(j.lines)) | {"lines": []} for j in reversed(JOBS[-20:])],
        }
        if url.path in routes:
            return self.guarded(routes[url.path])
        if url.path == "/api/job":
            job = next((j for j in JOBS if j.id == q.get("id", [""])[0]), None)
            if not job:
                return self.send(404, {"error": "no such run"})
            return self.send(200, job.view(int(q.get("since", ["0"])[0] or 0)))
        self.send(404, {"error": "not found"})

    def do_POST(self):
        if not self.local():
            return
        # A page on another site can't post here: the browser's preflight for a JSON body is refused (no CORS
        # headers), and a form post fails the Content-Type check.
        if self.headers.get("Content-Type", "").split(";")[0] != "application/json":
            return self.send(415, {"error": "JSON only"})
        length = int(self.headers.get("Content-Length") or 0)
        try:
            body = json.loads(self.rfile.read(length) or b"{}")
        except json.JSONDecodeError:
            return self.send(400, {"error": "the body isn't JSON"})
        url = urlparse(self.path)
        if url.path == "/api/run":
            return self.guarded(lambda: start(body.get("key", ""), body.get("values") or {}).view())
        if url.path == "/api/stop":
            job = current()
            if job and job.proc:
                job.proc.terminate()
                return self.send(200, {"stopped": job.title})
            return self.send(409, {"error": "nothing is running"})
        self.send(404, {"error": "not found"})


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--port", type=int, default=8099)
    p.add_argument("--open", action="store_true", help="open the page in a browser")
    args = p.parse_args()
    server = ThreadingHTTPServer(("127.0.0.1", args.port), Handler)
    url = f"http://127.0.0.1:{args.port}/"
    print(f"Gazelle console: {url}  (Ctrl-C stops it; run logs go to {LOG_DIR})")
    if args.open:
        webbrowser.open(url)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        job = current()
        if job and job.proc:
            job.proc.terminate()
    return 0


if __name__ == "__main__":
    sys.exit(main())
