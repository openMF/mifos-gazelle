# Mifos Gazelle Deployment Guide

[![Mifos](https://img.shields.io/badge/Mifos-Gazelle-blue)](https://github.com/openMF/mifos-gazelle)

> Mifos Gazelle v2.0.0 — March 2026. Deploys MifosX, Payment Hub EE, and Mojaloop vNext Beta1 on Kubernetes.

## Table of Contents
- [Goal](#goal-of-mifos-gazelle)
- [Features](#mifos-gazelle-features)
- [Prerequisites](#prerequisites)
- [macOS Quick Start](#macos-quick-start)
- [Quick Start](#quick-start)
- [Deployment Options](#deployment-options)
- [What to Do Next](#what-to-do-next)
  - [Deployed Web Consoles](#deployed-web-consoles)
  - [Test a Payment](#execute-a-transfer-from-greenbank-to-bluebank)
  - [Check every payment flow](TESTING.md)
  - [Test Bulk Processing](BULK.md)
- [Application Deployment Modes](#application-deployment-modes)
- [Payment Hub EE Architecture](#payment-hub-ee-architecture)
- [Cleanup](#cleanup)
- [Accessing Deployed Applications](#accessing-deployed-applications-dpgs)
- [Kibana Dashboards](#kibana-dashboards)
- [Demo Tools](#demo-tools)
- [Adding Tenants to MifosX](#adding-tenants-to-mifosx)
- [Development Status](#development-status)
- [Known Issues](#known-issues)
- [FAQ](#faq)
- [Release Notes and Versions](RELEASE-NOTES.md)

---

## Goal of Mifos Gazelle

Mifos Gazelle provides a very simple kubernetes based installation for cloud native Digital Public Goods (DPGs) — initially MifosX (core banking), Payment Hub EE (payment orchestration), and Mojaloop vNext Beta1 (payment switch). The goal is a rapidly deployable showcase and lab environment that others can build on.

> **IMPORTANT:** v2.0.0 is recommended for development, test, and demonstration only. Security hardening has not yet occurred, so it is NOT currently production ready. 

---

## Mifos Gazelle Features

- Installs each or all 3 DPGs in a reliable, repeatable and integrated way with demonstration data generated and loaded so that end to end testing of transactions is immediately available after deployment. 
- Bash scripts designed to be readable and modifiable
- Full installation in ~15 minutes on capable hardware
- Fully functioning MifosX with multi-tenant support
- Fully functioning vNext (Beta1) with integrated test environment and pre-loaded demo data
- Deployed Payment Hub EE with Operations Web UI

---

## Prerequisites

**Linux (primary)**
- Ubuntu 22.04 or 24.04 LTS (x86_64 or ARM64)
- 16 GB RAM minimum (less if deploying individual components)
- 75 GB+ free space in home directory
- Non-root user with sudo privileges

**macOS** (developer use only) — see [macOS Quick Start](#macos-quick-start) below. Not a primary tested platform; intended for contributors developing and testing Gazelle locally.

---

## macOS Quick Start

> **Note:** macOS is a secondary, developer-oriented platform. Ubuntu 22.04/24.04 LTS is the primary tested and CI-validated environment — all CI runs on Ubuntu and production deployments should use Linux. macOS support exists to help contributors to the Mifos Gazelle project run and test the full stack locally on their development machines without needing a separate Linux host. Expect occasional rough edges, and please report issues on the `#mifos-gazelle-dev` Slack channel.

Gazelle runs on macOS using [Colima](https://github.com/abiosoft/colima) as the Kubernetes provider. Colima is a lightweight, open-source CLI tool that runs a Lima VM with k3s and containerd — the same k3s version used on Linux, so behaviour is identical across environments. It was chosen over alternatives (Rancher Desktop, Docker Desktop, OrbStack) because it is free, resource-efficient, installs cleanly via Homebrew, and does not require a GUI or a paid licence.

Colima's `socket_vmnet` network backend gives the VM a dedicated routable IP address (`192.168.5.x`) on the host. This is required because the k3s load-balancer (klipper-lb) uses iptables DNAT for ports 80 and 443, which bypasses Lima's port-forwarding and means `127.0.0.1` does not reach the NGINX ingress. The VM IP is used in `/etc/hosts` automatically by the installer.

**Requirements**
- macOS 13 Ventura or later (Apple Silicon M-series or Intel)
- 16 GB RAM (12 GB allocatable to the Colima VM)
- 50 GB+ free disk space — all images and k3s state live inside the Colima VM disk image; a full 3-DPG deployment uses roughly 25–30 GB inside the VM
- Non-root user — run `sudo ./setup-env.sh -e mac -u $USER` once, then `./run.sh -m deploy -a all`

**First run** installs everything automatically:
- Homebrew (if absent)
- Homebrew bash 4+ (macOS ships bash 3.2; the script re-execs itself)
- Colima, Docker, docker-compose, kubectl, helm, k9s, kubectx, kustomize

```bash
git clone --branch main https://github.com/openMF/mifos-gazelle.git
cd mifos-gazelle
sudo ./setup-env.sh -e mac -u $USER   # one-time: Homebrew, Colima, /etc/hosts
./run.sh -m deploy -a all             # deploy (no sudo needed)
```

**After deployment — browser notes**

- Third-party browsers (Firefox, Chrome, Opera) require **Local Network** permission to reach the Colima VM IP. Grant it at: *System Settings → Privacy & Security → Local Network → enable the browser*. Safari works without this as a system app.
- Browsers require a one-time certificate acceptance: visit `https://mifos.mifos.gazelle.test` first and click through the self-signed certificate warning before logging in.

---

## Quick Start

```bash
cd $HOME
git clone --branch main https://github.com/openMF/mifos-gazelle.git
cd mifos-gazelle
sudo ./setup-env.sh -e local -u $USER   # Ubuntu/Linux: k3s, tools, /etc/hosts
./run.sh -m deploy -a all               # deploy all components (no sudo)
```

The deployment takes 10–20 minutes.  See [Deployment times out](#deployment-times-out-waiting-for-pods) in the FAQ if deployments time out on slower hardware.

---

## Deployment Options

**`setup-env.sh` flags** (run with sudo — one-time environment setup):

| Flag | Description | Values | Default |
|------|-------------|--------|---------|
| `-f` | Config file path | path to `.ini` | `config/config.ini` |
| `-m` | Mode | `setup`, `cleanall` | `setup` |
| `-e` | Cluster environment (required) | `local`, `mac`, `remote` | `local` |
| `-u` | Non-root user (required) | `$USER` | — |
| `-d` | Debug output | `true`, `false` | `false` |
| `-y` | Non-interactive (CI/pipeline) — auto-accept all changes | — | — |
| `-h` | Show help | — | — |

**`run.sh` flags** (no sudo required — cluster operations):

| Flag | Description | Values | Default |
|------|-------------|--------|---------|
| `-f` | Config file path | path to `.ini` | `config/config.ini` |
| `-m` | Mode (required) | `deploy`, `cleanapps` | — |
| `-a` | Components | `all`, `infra`, `vnext`, `paymenthub`, `mifosx`, `mastercard-demo`, `setup-data` | `all` |
| `-e` | Cluster environment | `local`, `remote`, `mac` | `local` |
| `-d` | Debug output | `true`, `false` | `false` |
| `-r` | Force redeploy | `true`, `false` | `true` |
| `-h` | Show help | — | — |

`config/config.ini` is the central configuration file — it controls namespaces, repo branches, domains, and which components are enabled. Use `-f` to point to an alternative file (e.g. for per-environment variants). The file is self-documenting; all keys have inline comments.

---

## What to Do Next

Once `kubectl get pods -A` or `~/local/bin/k9s` shows all pods running:

1. **[Browse the web consoles](#deployed-web-consoles)** — MifosX, Operations Web, Zeebe Operate, MinIO, Kibana, vNext Admin
2. **[Run a test payment](#execute-a-transfer-from-greenbank-to-bluebank)** — send funds from Greenbank to Bluebank via the vNext switch
3. **[Test bulk processing](./BULK.md)** — submit a G2P bulk disbursement batch
4. **[Read the DPG docs](#dpg-documentation)** — upstream documentation for each component

---

### Deployed Web Consoles

> All URLs use the default domain `mifos.gazelle.test`. Ensure your browser machine has the correct `/etc/hosts` entries — see [Accessing Deployed Applications](#accessing-deployed-applications-dpgs).

**MifosX**

| Console | URL | Login |
|---------|-----|-------|
| MifosX Web Client | https://mifos.mifos.gazelle.test | mifos / password (select tenant: `default`, `greenbank`, `bluebank`, `redbank`) |

**Payment Hub EE**

| Console | URL | Login |
|---------|-----|-------|
| Operations Web | https://ops.mifos.gazelle.test | mifos / password (select tenant: `greenbank`, `bluebank` or `redbank`) |
| Zeebe Operate (BPMN monitor) | https://zeebe-operate.mifos.gazelle.test | console login*, then demo / demo |
| MinIO Console (object storage) | https://minio-console.mifos.gazelle.test | console login*, then root / password |
| Kibana (payment dashboards) | https://kibana.mifos.gazelle.test | console login* |

**Mojaloop vNext**

| Console | URL | Login |
|---------|-----|-------|
| vNext Admin UI | https://vnextadmin.mifos.gazelle.test | admin / superMegaPass |
| Redpanda Console (Kafka UI) | https://redpanda-console.mifos.gazelle.test | console login* |
| Mongo Express (MongoDB browser) | https://mongoexpress.mifos.gazelle.test | console login* |

\* **Console login.** The consoles that show payment data, or can change it, sit behind a browser login (NGINX basic auth), so they aren't open to anyone who can reach the cluster's ingress. That covers Zeebe Operate, MinIO, Kibana, Redpanda and Mongo Express, and Elasticsearch when its debug ingress is on. The user is `console_username` in `config/config.ini` (`admin`). The password is `console_password`; when it's empty, one is generated on the first deploy. Read it with:

```bash
kubectl get secret gazelle-console-auth -n infra -o jsonpath='{.data.password}' | base64 -d
```

**Not published:** the Zeebe gateway, zeebe-ops, the MinIO S3 API, connector-bulk, the AMS connector and account-mapper have no ingress, because they have no authentication of their own. Reach them with `kubectl port-forward`, for example `kubectl port-forward -n paymenthub svc/paymenthub-ee-zeebe-ops 8090:80`. Gazelle deploys its BPMNs that way.

---

### DPG Documentation

- vNext: https://github.com/mojaloop/platform-shared-tools/blob/main/packages/deployment/docker-compose-apps/README.md
- MifosX: [MIFOSX.md](MIFOSX.md) — components deployed by Gazelle and how to use them; upstream: https://docs.mifos.org/core-banking-and-embedded-finance/core-banking
- Payment Hub EE: https://mifos.gitbook.io/docs/payment-hub-ee/business-overview/vision

Join the `#mifos-gazelle` channel on [Mifos Slack](https://mifos.slack.com)

---

## Execute a Transfer from Greenbank to Bluebank

When all 3 DPGs are deployed, demonstration data is pre-loaded so you can immediately run a payment from a Greenbank customer to a Bluebank customer via the vNext switch.

```bash
./src/utils/make-payment.sh
```

To view the resulting transaction history across all tenants:
```bash
./src/utils/view-mifos-transactions.py
```

**Observe the results:**
- **Zeebe Operate** at https://zeebe-operate.mifos.gazelle.test (console login, then demo/demo) → Dashboard → PayerFundTransfer-greenbank → see the BPMN execution path (blue line)
- **Payment Hub Operations Web** at https://ops.mifos.gazelle.test (login: mifos/password, tenant greenbank) → transfers
- **vNext Admin UI** at https://vnextadmin.mifos.gazelle.test (login: admin/superMegaPass) → quotes and transfers
- **MifosX** at https://mifos.mifos.gazelle.test (login: mifos/password, tenant: greenbank or bluebank) → institution → clients → account → transactions (payer starts at $5000). See [known issues](#known-issues) for workarounds if issues with login

`./src/utils/make-payment.sh -v` checks both accounts after the payment. To check every payment flow at once
(single payments, batches, GovStack, vouchers), run `src/utils/batch/verify-payment-flows.py`. The optional Gazelle
console runs the same scripts from a web page and shows payments as they happen. Both are described in
[Checking a Deployment](TESTING.md).


---

## Application Deployment Modes

```bash
./run.sh -m deploy -a vnext       # Mojaloop vNext only
./run.sh -m deploy -a mifosx      # MifosX only
./run.sh -m deploy -a paymenthub  # Payment Hub EE only
```

---

## Payment Hub EE Architecture

Payment Hub EE uses a two-layer deployment managed entirely by Gazelle:

1. **Infrastructure (Helm)** — Zeebe, MySQL, Redis, MinIO, and Kafka are deployed via the `paymenthub-infra` Helm chart into the `paymenthub` namespace.
2. **App components (Kubernetes operator)** — all PHEE application components (connector-channel, bulk-processor, operations-app, connector-mojaloop, identity-account-mapper, etc.) are managed by a Kubernetes operator from [openMF/paymenthub-ee-k8s-operators](https://github.com/openMF/paymenthub-ee-k8s-operators) (formerly `ph-ee-k8s-operators`). The operator watches `PaymentHubDeployment` custom resources (CRD: `paymenthubdeployments.gazelle.mifos.io`) and reconciles the Deployments, Services, and Ingresses for each component.

CR definitions live in `src/deployer/operators/paymenthub/config/cr/` — one file per component. To re-apply modified CRs to a running cluster without a full redeploy:

```bash
./src/utils/apply-crs.sh          # apply immediately
./src/utils/apply-crs.sh --wait   # apply and wait for all CRs to reconcile
```

---

## Cleanup

```bash
# Remove all cluster apps (keep k3s and images)
./run.sh -m cleanapps -a all
./run.sh -m cleanapps -a mifosx
./run.sh -m cleanapps -a paymenthub
./run.sh -m cleanapps -a vnext

# Full environment teardown including k3s (requires sudo)
sudo ./setup-env.sh -m cleanall -e local   # Ubuntu: uninstall k3s, revert /etc/hosts
sudo ./setup-env.sh -m cleanall -e mac     # macOS: delete Colima VM, revert /etc/hosts
```

---

## Accessing Deployed Applications (DPGs)

Add the following to your **local** `/etc/hosts` (or Windows `C:\Windows\System32\drivers\etc\hosts`), where `<VM-IP>` is the server's IP address.

### MifosX

```
<VM-IP> mifos.mifos.gazelle.test
```

Login at https://mifos.mifos.gazelle.test with user `mifos` / password `password`. Select tenant: `default`, `greenbank`, `bluebank` or `redbank`.

For the MifosX components Gazelle deploys — Fineract, the web app, reporting, the workflow engine and credit bureau integration — and how to use each, see [MIFOSX.md](MIFOSX.md).

### vNext and the infrastructure consoles

```
<VM-IP> vnextadmin.mifos.gazelle.test
<VM-IP> fspiop.mifos.gazelle.test
<VM-IP> kibana.mifos.gazelle.test
<VM-IP> mongoexpress.mifos.gazelle.test
<VM-IP> redpanda-console.mifos.gazelle.test
```

### Payment Hub EE

```
<VM-IP> ops.mifos.gazelle.test
<VM-IP> ops-bk.mifos.gazelle.test
<VM-IP> keycloak-ops.mifos.gazelle.test
<VM-IP> minio-console.mifos.gazelle.test
<VM-IP> zeebe-operate.mifos.gazelle.test
<VM-IP> bulk-processor.mifos.gazelle.test
<VM-IP> channel.mifos.gazelle.test
```

The Operations Web UI (`ops`) needs `ops-bk` (its API) and `keycloak-ops` (its login) as well. One host per line works on Linux, macOS and Windows. On a local cluster `setup-env.sh` writes these names, plus the names of the optional components (OpenSPP, OpenG2P). The list lives in `src/utils/gazelle-hosts.sh`.

### Debug ingresses (off by default)

A default deploy publishes only the hosts above (GAZ-271). Five more ingresses are off, because nothing outside the cluster needs them: the raw Elasticsearch API and the MifosX workflow, credit-bureau, loan-module and message-gateway APIs. Elasticsearch itself is always deployed. Kibana, Operate and the importers reach it inside the cluster. To publish these ingresses, set `debug_ingresses = true` under `[kubernetes]` in `config/config.ini`, run `sudo ./setup-env.sh` (it adds the names below to `/etc/hosts` on a local cluster), and redeploy:

```
<VM-IP> elasticsearch.mifos.gazelle.test
<VM-IP> workflow.mifos.gazelle.test
<VM-IP> credit-bureau.mifos.gazelle.test
<VM-IP> loan-module.mifos.gazelle.test
<VM-IP> message-gateway.mifos.gazelle.test
```

Without them, reach a service with `kubectl port-forward`; the `src/utils/demo-*.sh` scripts do that for the MifosX modules.

---

## Kibana Dashboards

Payment Hub EE ships with pre-built Kibana visualizations and dashboards for monitoring payment flows.

**Import dashboards after deployment:**
```bash
# Set KIBANA_URL to your deployment's Kibana address, then run the script
export KIBANA_URL=https://kibana.mifos.gazelle.test
./src/utils/kibana-dashboard-setup.sh
```

The script imports objects from `src/utils/kibana-dashboards/` in the correct order: index patterns → searches → visualizations → lenses → dashboards. It reports a success/failure count on completion.

Access Kibana at https://kibana.mifos.gazelle.test (add to `/etc/hosts` as shown in [vNext Host Configuration](#vnext)).

---

## Demo Tools

Two companion tools exist for creating and presenting interactive demos using a live Gazelle deployment:

### Demo Creator

[mifos-gazelle-demo-creator](https://github.com/openMF/mifos-gazelle-demo-creator) — a Python terminal UI (TUI) for authoring, managing, and syncing demos to JFrog Artifactory.

```bash
git clone https://github.com/openMF/mifos-gazelle-demo-creator.git
cd mifos-gazelle-demo-creator
bash ./scripts/install_dependencies.sh
just setup && just run
```

Features: create demo steps, upload to JFrog, trigger Gazelle deployments with live log output.

### Demo Runtime

[mifos-gazelle-demo-runtime](https://github.com/openMF/mifos-gazelle-demo-runtime) — a React web app for running interactive demos against a live Gazelle deployment.

```bash
git clone https://github.com/openMF/mifos-gazelle-demo-runtime.git
cd mifos-gazelle-demo-runtime && npm install && npm start
# Open http://localhost:3000
```

Features: split-panel interface (instructions on the left, live DPG iframe on the right), demo catalogue loaded from JFrog, product and platform demo categories.

---

## Adding Tenants to MifosX

Mifos Gazelle deploys four default tenants: `default`, `greenbank`, `bluebank` and `redbank`.

1. Edit `config/mifos-tenant-config.csv` — add your tenant rows (DB host `postgres.infra.svc.cluster.local`, port `5432`, user `postgres`).
2. Apply: `src/utils/data-loading/update-mifos-tenants.sh -f ./config/mifos-tenant-config.csv`

3. The script handles everything else automatically: it creates each tenant's Postgres database, registers it in the `fineract_tenants` store, then **temporarily enables Liquibase and restarts fineract-server** so the new tenant schemas are built, and disables Liquibase again when done. No manual pod restart is needed.

4. Pass `-n` to skip the DB dump step (create + register + migrate only).

---

## Development Status

> Limitations below are those of the Mifos Gazelle configuration, not of the underlying DPGs.

- Operations-Web UI has been vastly improved but is still WIP
- Payment Hub EE mifos-v2.0.0 is deployed which is a branch that builds on v1.13.3 release and is reflected in the mifos-v2.0.0 branches of the Paymenthub EE repositories deployed by mifos-gazelle 
- ARM64 compatible with all 3 DPGs; Raspberry Pi 4 has a MongoDB limitation (requires ARMv8.2A) but Pi 5 is well tested now and works well for P2P payments i.e. make-payment.sh. 
- Memory reduction is still wip but 16GB generally works fine for all 3 DPGs on a single node.
---

## Known Issues

- The Payment Hub EE Helm tests (`helm test`) no longer apply: the components are deployed by the operator. Check a deployment with `src/utils/batch/verify-payment-flows.py` instead ([TESTING.md](TESTING.md)).
- Docker Hub rate limits (100 pulls/6 hrs per IP for anonymous users) can cause image pull failures — set credentials in `config/config.ini` under `[dockerhub]` to authenticate. See [FAQ](#docker-hub-rate-limit-errors-during-deployment).
- On 16GB systems, occasional pod OOM events require a pod restart or re-run
- Kubernetes Single-node only in Local Mode (no technical barrier; just not yet tested multi-node)
- Operations-Web can show wrong status for batches while the batch is being processed , check the transfers and once they are all done both batch status and totals should be correct
- Postman collections not yet fully adapted to Gazelle environment
- Some issues on older Intel/Opteron hardware with nginx, MongoDB, and ElasticSearch
- **Security:** the deployment is not hardened — use for dev/test/demo only
- **MifosX Web-app login needs a one-time certificate acceptance** ([GAZ-260](https://mifosforge.jira.com/browse/GAZ-260)). The web-app always calls Fineract at `https://mifos.mifos.gazelle.test`, whether the page itself is opened over http or https, and the ingress serves NGINX's self-signed certificate. Until the browser has accepted that certificate it drops those calls, and the web-app reports a wrong username or password. Open `https://mifos.mifos.gazelle.test` once, accept the security warning, then log in with mifos/password. Steps and videos for Safari, Chrome and Firefox: [workaround instructions](./mifosx_workaround/web-app_workaround.md).
- MifosX Web-app Edge and other browsers have not been tested.

---

## FAQ

### Deployment times out waiting for pods

MifosX runs Liquibase database migrations on first boot, which can take several minutes on slower hardware. Increase `startup_timeout` in `config/config.ini` and re-run:

```ini
[general]
startup_timeout = 1200  # default — modern hardware
startup_timeout = 1800  # Raspberry Pi or slow disks
```

To monitor progress while waiting:
```bash
kubectl get pods -n mifosx -w
kubectl logs -n mifosx -l app=fineract-server --tail=100 -f
```

### Docker Hub rate limit errors during deployment

Docker Hub limits anonymous pulls to 100 per 6 hours per IP. Set credentials in `config/config.ini` to authenticate:

```ini
[dockerhub]
DOCKERHUB_USERNAME = your-dockerhub-username
DOCKERHUB_PASSWORD = your-dockerhub-password
DOCKERHUB_EMAIL    = your-email@example.com
```

Or pass them as environment variables:
```bash
export DOCKERHUB_USERNAME=your-username
export DOCKERHUB_PASSWORD=your-password
export DOCKERHUB_EMAIL=your-email@example.com
sudo -E ./run.sh -u $USER -m deploy -a all
```

When credentials are set, `src/utils/k3s-docker-login.sh` creates a `dockerhub-secret` in each namespace and patches all service accounts with `imagePullSecrets` automatically.

### Operations-Web shows "REJECTED" or "null" status during batch processing

This is expected. During batch processing, individual transfer records pass through intermediate states that can appear as `REJECTED`, `null`, or similar in the Operations-Web UI. **The correct final status is set when processing completes** (typically 60–90 seconds after batch submission). Refresh the page after processing finishes to see accurate results.

The database is always the authoritative source:
```bash
# each tenant has its own database: greenbank, bluebank, redbank
kubectl exec -n paymenthub operationsmysql-0 -- sh -c 'mysql -uroot -p"$MYSQL_ROOT_PASSWORD" greenbank \
  -e "SELECT BATCH_ID, TOTAL_TRANSACTIONS, COMPLETED, FAILED, STATUS FROM batches ORDER BY ID DESC LIMIT 5"'
```

### MifosX fails to start / Liquibase migration error

Check the fineract-server logs:
```bash
kubectl logs -n mifosx -l app=fineract-server --tail=200
kubectl describe pod -n mifosx -l app=fineract-server
```

If the pod keeps restarting, check PostgreSQL (Fineract's database) is healthy:
```bash
kubectl get pods -n infra
kubectl logs -n infra postgres-0 --tail=50
```

### Cannot reach web UIs in browser

Ensure the `/etc/hosts` entries (or Windows hosts file) are set on the machine where your **browser** runs, pointing to the Gazelle server IP. See [Accessing Deployed Applications](#accessing-deployed-applications-dpgs).

### make-payment.sh fails or returns errors

The test payment script requires that demonstration data (clients, accounts, and vNext oracle registrations) was successfully generated and loaded during deployment. This can silently fail if MifosX was still starting up when the data generation step ran (e.g. Liquibase migration not yet complete).

**Re-run data generation:**
```bash
./run.sh -m deploy -a setup-data
```

This reruns only the data generation and loading step — it does not redeploy any components. After it completes, retry `./src/utils/make-payment.sh`.

**To verify data is present before retrying:**
```bash
# Check MifosX has clients in greenbank and bluebank tenants
./src/utils/view-mifos-transactions.py

# Check a payment between two banks goes through, the vNext lookup included
./src/utils/batch/verify-payment-flows.py --only endpoints payment-interop
```

### MifosX Login issue

If the MifosX web-app says the username or password is wrong although mifos/password is correct, the browser hasn't yet accepted Gazelle's self-signed certificate (see [Known Issues](#known-issues)). Open `https://mifos.mifos.gazelle.test`, accept the warning, and log in again. Browser-by-browser steps: [workaround instructions](./mifosx_workaround/web-app_workaround.md).


