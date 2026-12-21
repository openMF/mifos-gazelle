# Mifos Gazelle v2.1.0 Release Notes (DRAFT)

## Major New Features

- **MifosX is now fully deployed** — previously Gazelle brought up Fineract and the web app only. `./run.sh -m deploy -a mifosx` now also deploys all five MifosX extension modules: Pentaho reporting, the Flowable workflow engine, credit bureau integration, SMS & messaging, and loan assessment
- **MifosX on PostgreSQL** — the MifosX stack moved off MySQL/MariaDB onto Gazelle's shared PostgreSQL, so every component and module shares one database engine instead of running its own (GAZ-305)
- **Pentaho reporting** — the reporting plugin is staged into the Fineract pod at startup, registering 44 Pentaho reports alongside Fineract's built-in ones. See the release note below on the outstanding upstream fix (GAZ-306)
- **Workflow Engine (Flowable)** — BPMN client onboarding, offboarding, transfer, and loan origination, disbursement and cancellation, driven against Fineract over REST (GAZ-308)
- **Credit Bureau integration** — registers bureau credentials and fetches credit reports, running in mock mode so it returns a report built from real Fineract client data without live bureau credentials (GAZ-307)
- **SMS & Messaging** — the message gateway, sending through its built-in Dummy provider so the pipeline can be exercised without a real SMS provider (GAZ-319, GAZ-357)
- **Loan Assessment** — an event-driven module that consumes Fineract's loan events from Kafka and records a risk assessment (GAZ-318, GAZ-356)
- **One-command demos for every module** — `src/utils/demo-workflow.sh`, `demo-credit-bureau.sh`, `demo-message-gateway.sh` and `demo-loan-module.sh` each exercise a module end to end and print a readable result, so the modules can be tried without reading their APIs first
- **MifosX documentation** — `docs/MIFOSX.md` describes every deployed component, how to use it, the pattern for adding a new module, and the known limitations (GAZ-327)
- **Version pins and an upgrade path** — `VERSIONS.md` records every pinned image in one place with no `:latest` tags, and `UPGRADE-RUNBOOK.md` is the checklist for adopting a future MifosX release (GAZ-309)
- **macOS Support** — Full deployment on macOS via Colima/k3s; `run.sh` automatically installs Homebrew, Colima, Docker, and Docker Compose on first run
- **macOS Setup Module** — macOS/Colima setup logic extracted into a dedicated `src/environmentSetup/mac_setup.sh` for cleaner separation of concerns
- **GovStack Cross-Border Payment Support** — Added `cert-manager` for CORS handling and a GovStack cross-border client deployment script with batch payment features
- **Configurable Helm Timeout** — Helm chart install timeout is now configurable via `config.ini` (`startup_timeout`), replacing a hard-coded value
- **Claude.md** — project file for Claude-code, it streamlines AI code development for claude-code users (/devs)

## Notable Changes

- Updated MifosX to the 25.12.25 release line — Apache Fineract 1.14.0 and a multi-architecture web-app build (GAZ-45)
- Each MifosX module is reachable at its own hostname rather than through `kubectl port-forward` (GAZ-319)
- The MifosX deploy now warns when an image referenced by the manifests cannot be found in a registry, instead of failing later as an image-pull error
- Enriched the MifosX demo data with a savings product on CASH accounting, so deposits and withdrawals post general-ledger entries and the accounting reports have something to report (GAZ-306)
- Fixed the workflow engine's init container hanging on ARM64 when `apk add curl` failed (GAZ-342)
- Fixed out-of-memory pods and the resulting `make-payment` failure on a full deployment (GAZ-353)
- Added a build script for images that have to be built rather than pulled, with multi-architecture support (GAZ-317)
- Every demo script fails with a clear message if MifosX is not deployed, rather than hanging (GAZ-345, GAZ-346)
- Fixed `setup-env.sh` so it installs `python3-venv`/`pip` and completes on a fresh Ubuntu 22.04 or 24.04 host (GAZ-310)
- Fixed vNext pods crash-looping on Colima (macOS)
- Fixed macOS/Linux platform detection in `commandline.sh`
- Fixed Bitnami Helm chart registry path (`oci://registry-1.docker.io/bitnamicharts`) reverting a regression
- Fixed `kubectl` client skew issue in `deploy-operator.sh` and `k8s.sh`
- Fixed command-line argument parsing to require correct hyphenated flag syntax (GAZ-227)
- Improved remote cluster support: domain name detection and kubeconfig handling
- Improved Mastercard CBS demo integration and testing (GAZ-281)
- Refactored core scripts to follow Google Shell Style Guide — functions renamed to `snake_case`, dead code removed
- Default `environment` in `config.ini` restored to `local`
- Added `CLAUDE.md` developer guide to the repository
- Added CLA contributor check to CI workflow

## Known Limitations — MifosX

- **Pentaho reports do not run yet.** The plugin deploys and its reports register, but running one fails: the published plugin cannot resolve the per-tenant datasource. The fix is merged upstream in `openMF/mifos-reporting-plugin` (PR #513) and Gazelle installs the published artifact, so reporting starts working once a fixed release is cut — no Gazelle change needed.
- **Three module images are temporary.** The workflow engine, credit bureau and loan assessment modules publish no container image upstream, so Gazelle builds them from source and pins images in a personal DockerHub namespace. They should move to `openMF` images once published. `VERSIONS.md` and `docs/MIFOSX.md` record the pins and the build commands.
- **No live SMS or email provider is configured.** The message gateway sends through its built-in Dummy provider, which simulates delivery inside the cluster. Wiring a real provider is a deployment-time decision.
- **The loan assessment module only sees the `default` tenant.** Loan activity on `greenbank`, `bluebank` or `redbank` produces no events for it to consume.

`docs/MIFOSX.md` carries the full list along with troubleshooting.

## Payment Hub EE 2.0.0

Gazelle 2.1.0 deploys Payment Hub EE 2.0.0: the `openMF/paymenthub-ee-*` repositories on Java 21 and Spring Boot 3.4, run by the Payment Hub Kubernetes operator from `PaymentHubDeployment` resources.

**What works:**
- single payments (`src/utils/make-payment.sh`);
- all four batch scenarios: Mojaloop and closedloop, each with and without GovStack account lookup (`src/utils/batch/verify-batches.py`);
- the Operations UI for the three demo tenants (greenbank, bluebank, redbank), showing Payment Hub's real data.

### Changes in this release

- **The Operations API needs a token** (GAZ-371). The BFF runs with authorization on. The Operations UI and Gazelle's batch scripts get a token from the `paymenthub` Keycloak realm, and connector-bulk sends one on its batch detail call.
- **A transfer the switch never answers no longer waits forever** (PHEE-476). It ends at the transfer's expiry plus a grace period. A rejected transfer is now imported as `FAILED`, not `COMPLETED`, and the bulk merge loop stops when it makes no progress.
- **Batch figures are right** (PHEE-480, PHEE-427, PHEE-433):
  - a running batch shows no completed time, and its start time stays put;
  - closedloop amounts come from the transactions themselves;
  - batch summary failures say why;
  - mock-payment-schema's batch detail pages correctly.
- **The Operations UI** shows amounts as Payment Hub returns them, not divided by 100 (PHEE-416). Its screens show Payment Hub's data, or an empty state, instead of bundled mock data, and Settings no longer reports saving what it didn't save (PHEE-468).
- **Container images start Java in exec form** (PHEE-449), so environment variables with `-` in their names reach the application. Before, they were silently dropped.
- **The Zeebe Kafka exporter is `paymenthub-ee-exporter` 2.0.0** (PHEE-465, GAZ-383). It's renamed from `hu.dpc` to `org.mifos.phee` packages, with the Zeebe Community License attached. A failed download now stops the broker's start, instead of starting it without its exporter.
- **Old demo tenants removed** (gorilla, rhino, lion and others) from every repository and BPMN (PHEE-414).
- **Exact image pins:** every Payment Hub image is pinned to the build of a known commit (GAZ-378, GAZ-349), listed below.

### Images

| Component | Image | Built from (`openMF` dev) |
|---|---|---|
| account-mapper | `paymenthub-ee-account-mapper@sha256:7fdb89de…` | `26811c9` |
| bff | `paymenthub-ee-bff:dev-fde7aca` | `fde7aca` |
| bulk-processor | `paymenthub-ee-bulk-processor:dev-9d1332f` | `9d1332f` |
| connector-ams-mifosx | `paymenthub-ee-connector-ams-mifosx:dev-bf91d06` | `bf91d06` |
| connector-bulk | `paymenthub-ee-connector-bulk:dev-6e0a0bf` | `6e0a0bf` |
| connector-channel | `paymenthub-ee-connector-channel:dev-a73bb9e` | `a73bb9e` |
| connector-mojaloop | `paymenthub-ee-connector-mojaloop:dev-ec1dbec` | `ec1dbec` |
| mock-payment-schema (e2e-tests) | `paymenthub-ee-connector-mock-payment-schema:dev-2a72898` | `2a72898` |
| importer-rdbms, importer-es, zeebe-ops (data-pipeline) | `paymenthub-ee-importer-rdbms:dev-286ea05`, `…-importer-es:dev-286ea05`, `…-zeebe-ops:dev-286ea05` | `286ea05` |
| Kafka exporter (data-pipeline) | `paymenthub-ee-exporter-2.0.0.mifos-20261128.012627-1.jar` (Mifos JFrog) | `286ea05` |
| notifications | `paymenthub-ee-notifications:dev-517a570` | `517a570` |
| operationsui-react | `paymenthub-ee-operationsui-react:dev-6edef73` | `6edef73` |
| p2g | `paymenthub-ee-p2g:dev-58449c3` | `58449c3` |
| vouchers | `paymenthub-ee-vouchers:dev-87a8b95` | `87a8b95` |
| operator (k8s-operators) | `paymenthub-ee-k8s-operators:dev-7350a2c` | `7350a2c` |

All images are on Docker Hub under `openmf/`. When the repositories are tagged `v2.0.0`, these pins move to the `v2.0.0` images.

### Known limitations — Payment Hub EE

- **Mojaloop vNext Beta1 is deprecated upstream** (October 2025):
  - it ignores a transfer's expiry on prepare and fulfil;
  - `GET /transfers` always reports `COMMITTED`.

  Payment Hub works around neither. Payer transfers end at expiry plus grace instead (PHEE-476).
- **Mojaloop transfers with decimal amounts fail at quoting** in this setup ("Quote already exists"); whole amounts work. Under investigation.
- **The service APIs have no authentication of their own:** connector-channel, bulk-processor's batch intake and account-mapper. Only the BFF checks a token. Gazelle doesn't expose account-mapper; access to the other ingresses is the deployment's to restrict.
- **The Operations UI logs in with the password grant** (not Authorization Code + PKCE), and keeps its tokens in the browser's local storage.
- **Roles are realm-wide.** A user in two tenants has the same rights in both, and the UI makes no role checks yet.

## Tickets

EPIC: [GAZ-268 - release 2.1.0](https://mifosforge.jira.com/browse/GAZ-268)<br>
[GAZ-45 - Update MifosX images to the 25.12.25 release](https://mifosforge.jira.com/browse/GAZ-45)<br>
[GAZ-305 - Move to Postgres instead of MySQL for MifosX](https://mifosforge.jira.com/browse/GAZ-305)<br>
[GAZ-306 - Add the Pentaho reporting plugin as a MifosX module](https://mifosforge.jira.com/browse/GAZ-306)<br>
[GAZ-307 - Add the Credit Bureau as a module to the MifosX deployment](https://mifosforge.jira.com/browse/GAZ-307)<br>
[GAZ-308 - Add the Workflow Engine (Flowable) as a MifosX module](https://mifosforge.jira.com/browse/GAZ-308)<br>
[GAZ-309 - Document the upgrade process for future MifosX releases](https://mifosforge.jira.com/browse/GAZ-309)<br>
[GAZ-310 - Install python3-venv/pip so setup completes on fresh Ubuntu](https://mifosforge.jira.com/browse/GAZ-310)<br>
[GAZ-317 - Build images for the host architecture and support arm64](https://mifosforge.jira.com/browse/GAZ-317)<br>
[GAZ-318 - Add the Loan Assessment as a module to the MifosX deployment](https://mifosforge.jira.com/browse/GAZ-318)<br>
[GAZ-319 - Add the message-gateway as a module to the MifosX deployment](https://mifosforge.jira.com/browse/GAZ-319)<br>
[GAZ-327 - Add documentation for MIFOSX.md](https://mifosforge.jira.com/browse/GAZ-327)<br>
[GAZ-342 - Fix the Workflow init container hang on ARM64](https://mifosforge.jira.com/browse/GAZ-342)<br>
[GAZ-345 - Credit Bureau: make it usable and demoable in Gazelle](https://mifosforge.jira.com/browse/GAZ-345)<br>
[GAZ-346 - Workflow Engine: make it usable and demoable in Gazelle](https://mifosforge.jira.com/browse/GAZ-346)<br>
[GAZ-353 - Fix OOM pods and make-payment failure on full deployment](https://mifosforge.jira.com/browse/GAZ-353)<br>
[GAZ-356 - Loan Assessment: make it usable and demoable in Gazelle](https://mifosforge.jira.com/browse/GAZ-356)<br>
[GAZ-357 - Message-gateway: make it usable and demoable in Gazelle](https://mifosforge.jira.com/browse/GAZ-357)<br>
[GAZ-227 - commandline.sh allows parameters without preceding minus sign](https://mifosforge.jira.com/browse/GAZ-227)<br>
[GAZ-259 - Improve deployment resilience](https://mifosforge.jira.com/browse/GAZ-259)<br>
[GAZ-281 - Mastercard Test and help integrate solution into GovStack Sandbox Env](https://mifosforge.jira.com/browse/GAZ-281)<br>

Payment Hub EE 2.0.0 (stories [PHEE-478](https://mifosforge.jira.com/browse/PHEE-478) and [PHEE-479](https://mifosforge.jira.com/browse/PHEE-479)):<br>
[PHEE-476 - A transfer the switch never answers waits forever; rejected transfers import COMPLETED](https://mifosforge.jira.com/browse/PHEE-476)<br>
[PHEE-480 - A running batch shows a completed time; its start time moves](https://mifosforge.jira.com/browse/PHEE-480)<br>
[PHEE-416 - Ops UI shows every amount divided by 100](https://mifosforge.jira.com/browse/PHEE-416)<br>
[PHEE-468 - Ops UI screens show bundled mock data, and fake write success](https://mifosforge.jira.com/browse/PHEE-468)<br>
[PHEE-449 - A shell-form image CMD drops env vars with - in the name](https://mifosforge.jira.com/browse/PHEE-449)<br>
[PHEE-427 - connector-bulk issues from its PR #6](https://mifosforge.jira.com/browse/PHEE-427)<br>
[PHEE-433 - e2e-tests issues from its PR #4](https://mifosforge.jira.com/browse/PHEE-433)<br>
[PHEE-424 - connector-mm-gsma Docker and other issues from its PR #5](https://mifosforge.jira.com/browse/PHEE-424)<br>
[PHEE-465 - Zeebe Community License code in the exporter; hu.dpc package names](https://mifosforge.jira.com/browse/PHEE-465)<br>
[PHEE-414 - Remove gorilla and other old tenants](https://mifosforge.jira.com/browse/PHEE-414)<br>
[GAZ-371 - Run the BFF with authorization on](https://mifosforge.jira.com/browse/GAZ-371)<br>
[GAZ-377 - vNext transfers handler crash](https://mifosforge.jira.com/browse/GAZ-377)<br>
[GAZ-378 - Deploy and test reliability](https://mifosforge.jira.com/browse/GAZ-378)<br>
[GAZ-383 - Use the published paymenthub-ee-exporter jar](https://mifosforge.jira.com/browse/GAZ-383)<br>
[GAZ-349 - Release preparations](https://mifosforge.jira.com/browse/GAZ-349)<br>

---

# Mifos Gazelle v2.0.0 Release Notes

## Major New Features

- **Raspberry Pi Compatibility** - Full and stable Raspberry Pi deployment onto a Pi5 16GB with all components deployed
- **Payment Hub v2.0.0 preview** - Extensive Updates to Payment Hub EE with a pre-release view, including upgraded UI, tested workflows, GovStack support
- **config.ini** - Config.ini available for adding configurations to deployments and enabling demo setups
- **Reduced Memory Utilization** - All components now require less than 16GB memory
- **Data Generation and Population** - for MifosX and PaymentHub EE and VNext to allow for demos
- **Mastercard CBS Connector Demo** - A demo version of the Mastercard CBS Connector which can be configured to connect to the Mastercard Sandbox instance
- **Updated version of the k9s kubernetes utility automatically installed** - in ~/local/bin/k9s 
- **Installation to local or remote clusters** - remote cluster deployment included
- **Demo Creator** - Standalone Demo Creator which allows for the creation of demos using Mifos Gazelle components [Mifos Gazelle Demo Creator](https://github.com/openMF/mifos-gazelle-demo-creator)
- **Demo Runtime** - Standalone Demo Runtime environment that allows guided navigation in demos with Mifos Gazelle components [Mifos Gazelle Demo Runtime](https://github.com/openMF/mifos-gazelle-demo-runtime)
- **Significant Documentation** - New updated documentation for Bulk operations, GovStack Operation, Mastercard CBS Demo, PHEE Releases, Raspberry Pi, Postman collections.


## Noteable changes
- fixes binami issues
- dockerhub ratelimiting workaround/enhancements
- Simplified and re-organised deployment scripts supporting modularity
- Updated Kubernetes to v1.35

## MifosX Components

### Fineract: v1.12.0
- Image built outside of Mifos infrastructure
- Exact history and status difficult to determine

### Mifos Web App
- **Version**: v250621
- Image built outside of Mifos infrastructure
- Exact history and status difficult to determine

---

## PaymentHub EE Components (-mifos-2.0.0)

The working branch for the next release is **`mifos-v2.0.0`** — the placeholder branch on which future PHEE v2.0.0 versions are built.
All of the active components have now been merged into current dev branch and will be developed further from there so the mifos-v2.0.0 commit into dev aloing with this table gives traceable history of each component and their versions.
The current Gazelle deployment is based on **PHEE v1.13.3** (reference: Release Notes v1.13.1-1).

> **Repository naming:** Since this v2.0.0 work, the upstream `openMF` repos below have been progressively
> renamed from a `ph-ee-*` prefix to `paymenthub-ee-*` (not every component has moved yet). Component
> names below are kept as originally written for historical accuracy, with the current name noted
> alongside each. See [PHEE-RELEASE-HISTORY.md](PHEE-RELEASE-HISTORY.md#repository-naming-ph-ee---paymenthub-ee-)
> for the full old-name → new-name mapping and its caveats.

---

## Active Components (deployed by Gazelle)

| Component | Gazelle Branch | Version Lineage |
|-----------|---------------|-----------------|
| `ph-ee-connector-channel` → `paymenthub-ee-connector-channel` | `mifos-v2.0.0` | `v1.11.0-gazelle-1.1.0` + v1.12.2 + CORS fixes |
| `ph-ee-connector-bulk` → `paymenthub-ee-connector-bulk` | `mifos-v2.0.0` | `v1.1.0-gazelle-1.1.0` + PHEE v1.13.3 (tag v1.2.1) |
| `ph-ee-bulk-processor` → `paymenthub-ee-bulk-processor` | `mifos-v2.0.0` | master ≡ PHEE v1.13.3 (tag v1.13.1) |
| `ph-ee-connector-ams-mifos` → `paymenthub-ee-connector-ams-mifosx` | `mifos-v2.0.0` | `tomtest-v1.15.0` (already merged PHEE v1.13.3, tag v1.17.3) — note: shared with other users |
| `ph-ee-connector-mojaloop-java` → `paymenthub-ee-connector-mojaloop` | `mifos-v2.0.0` | tag v1.5.2 (master = v1.5.2 as at Nov 2025) |
| `ph-ee-identity-account-mapper` → `paymenthub-ee-account-mapper` | `mifos-v2.0.0` | `v1.6.0-gazelle-1.1.0` + tom-work + v1.6.2 (PHEE v1.13.3) + other fixes |
| `ph-ee-connector-mock-payment-schema` → `paymenthub-ee-e2e-tests` (module) | `mifos-v2.0.0` | `v1.6.0-gazelle-1.1.0` + v1.6.1 (PHEE v1.13.3), updated to JDK 17 |
| `ph-ee-importer-rdbms` (unchanged upstream) | `mifos-v2.0.0` | `v1.13.1-gazelle-1.1.0` + tag v1.14.2 |
| `ph-ee-operations-app` → `paymenthub-ee-bff` | `mifos-v2.0.0` | `v1.17.1-gazelle-1.1.0` + tag v1.20.2 + JDK 17 updates |
| `ph-ee-operations-web` (unchanged) | `mifos-v2.0.0` | `v1.25.0-gazelle-1.1.0` + Dipan's UI changes (`v1.26.0-gazelle-1.2.0-beta`) |
| `ph-ee-zeebe-ops` (unchanged upstream) | `mifos-v2.0.0` | `v1.4.0-gazelle-1.1.0` (v1.5.0 tag may exist but unconfirmed / likely redundant) |
| `ph-ee-env-template` (retired) | `gazelle-dev` | From `v1.13.0-gazelle-1.1.0` |
| `ph-ee-connector-gsma-mm` → `paymenthub-ee-connector-mm-gsma` | `mifos-v2.0.0` | `v1.3.0-gazelle-1.1.0` + JDK 17 migration |

---

## Library Components

| Component | Gazelle Branch | Version Lineage |
|-----------|---------------|-----------------|
| `ph-ee-id-account-validator-impl` (unconfirmed) | `mifos-v2.0.0` | `v1.1.0-gazelle-1.1.0` |

---

## Needs Verification

| Component | Notes |
|-----------|-------|
| `ph-ee-exporter` (unconfirmed) | Version/branch to be confirmed |
| `ph-ee-connector-common` (unconfirmed) | Version unclear |

---

## Not Yet Used in Gazelle

| Component | Status |
|-----------|--------|
| `ph-ee-importer-es` → `paymenthub-ee-importer-es` | Not yet used |
| `ph-ee-connector-slcb` (unconfirmed) | Not yet used |
| `ph-ee-connector-ams-paygops` (unconfirmed) | Not yet used |
| `ph-ee-connector-ams-pesa` (unconfirmed) | Not yet used |
| `ph-ee-connector-mpesa` (unconfirmed) | Not yet used |
| `ph-ee-notifications` → `paymenthub-ee-notifications` | Not yet used |
| `message-gateway` (unchanged) | Not yet used |
| `ph-ee-vouchers` → `paymenthub-ee-vouchers` | Not yet used |
| `ph-ee-connector-crm` → `paymenthub-ee-connector-crm` | Not yet used |
| `ph-ee-bill-pay` → `paymenthub-ee-p2g` | Not yet used |

## Tickets

EPIC: [GAZ-29 - release 2.0.0](https://mifosforge.jira.com/browse/GAZ-29)<br>
Gazelle Scope: (note Payment Hub tickets are independantly logged)<br>
[GAZ-12 - Need to update and test all PaymentHub pipelines and image publishing](https://mifosforge.jira.com/browse/GAZ-12)<BR>
[GAZ-17 - Profile/Demo Creator](https://mifosforge.jira.com/browse/GAZ-17)<br>
[GAZ-20 - Update BPMN Handling](https://mifosforge.jira.com/browse/GAZ-20)<br>
[GAZ-22 - Update Mifos Gazelle to later version of PaymentHub EE](https://mifosforge.jira.com/browse/GAZ-22)<br>
[GAZ-27 - Mifos Gazelle Runtime GUI v1.0](https://mifosforge.jira.com/browse/GAZ-27)<br>
[GAZ-72 - Update openMF/mifos-gazelle repo to follow best practice may25](https://mifosforge.jira.com/browse/GAZ-72)<br>
[GAZ-129 - BUG:rel1.1.0 Raspberry Pi not working correctly on deployment](https://mifosforge.jira.com/browse/GAZ-129)<br>
[GAZ-185 - Improve Gazelle Deployment reliability across resource constrained environments](https://mifosforge.jira.com/browse/GAZ-185)<br>
[GAZ-186 - rename *bulk* charts consistently in ph-ee-env-template and Gazelle](https://mifosforge.jira.com/browse/GAZ-186)<br>
[GAZ-212 - ensure all paymenthub components that need zeebe-gw have correct wait..](https://mifosforge.jira.com/browse/GAZ-212)<br>
[GAZ-218 - remove prometheus installation from Mifos Gazelle 1.2.0](https://mifosforge.jira.com/browse/GAZ-218)<br>
[GAZ-219 - refactor and simplify Mifos Gazelle scripts undr /src](https://mifosforge.jira.com/browse/GAZ-219)<br>
[GAZ-220 - remove microk8s install code from mifos gazelle scripts](https://mifosforge.jira.com/browse/GAZ-220)<br>
[GAZ-221 - ensure Mifos Gazelle deploys to local or remote cluster](https://mifosforge.jira.com/browse/GAZ-221)<br>
[GAZ-223 - update Mifos Gazelle and MifosX, PHEE to use bitnamilegacy docker repo](https://mifosforge.jira.com/browse/GAZ-223)<br>
[GAZ-224 - ensure Mifos Gazelle can only use a non-root user for deployment](https://mifosforge.jira.com/browse/GAZ-224)<br>
[GAZ-225 - Remove Mifos Gazelle -v flag for k8s version](https://mifosforge.jira.com/browse/GAZ-225)<br>
[GAZ-232 - Need to enable local testing and development of Mifos Gazelle components such as PHEE](https://mifosforge.jira.com/browse/GAZ-232)<br>
[GAZ-233 - Integrate C4GT operations web updates into gazelle environment](https://mifosforge.jira.com/browse/GAZ-233)<br>
[GAZ-234 - build docker images for all PHEE mifos-v2.0.0](https://mifosforge.jira.com/browse/GAZ-234)<br>
[GAZ-235 - update mock-payment-schema to JDK17](https://mifosforge.jira.com/browse/GAZ-235)<br>
[GAZ-239 - Integrate Demo Creator and Runtime into latest release Gazelle Documentation](https://mifosforge.jira.com/browse/GAZ-239)<br>
[GAZ-240 - Update Test to most practical Kubernetes/K3s release](https://mifosforge.jira.com/browse/GAZ-240)<br>
[GAZ-241 - Documentation Review update and tidy](https://mifosforge.jira.com/browse/GAZ-241)<br>
[GAZ-242 - Testing and fixes in preperation for releases](https://mifosforge.jira.com/browse/GAZ-242)<br>
[GAZ-243 - finalise the documenting of the Mastercard Integration into Gazelle](https://mifosforge.jira.com/browse/GAZ-243)<br>
[GAZ-244 - Doucment the pre-release of PHEE incorporated(release component)](https://mifosforge.jira.com/browse/GAZ-244)<br>
[GAZ-259 - Improve deployment resilience](https://mifosforge.jira.com/browse/GAZ-259)<br>
[GAZ-260 - BUG:Can't login to current web-app on safari and chrome browsers](https://mifosforge.jira.com/browse/GAZ-260)<br>

## Recognition of Significant Contributors

<br>
Mifos would like to recognise the significant contributions of the following contributors to this release:

 - Tom Daly - [tdaly61](https://github.com/tdaly61)
 - Devarsh Shah - [devarsh10](https://github.com/devarsh10)
 - Yash Sharma - [yashsharma127](https://github.com/yashsharma127)
 - Pranav Deshmukh - [pranav-deshmukh](https://github.com/pranav-deshmukh)
 - Dipan Dhali - [dipandhali2021](https://github.com/dipandhali2021)
 - Abhinav Kumar - [abhinav-1305](https://github.com/abhinav-1305)
 - David Higgins - [DavidH-1](https://github.com/DavidH-1)

<BR>
<BR>
<BR>


# Mifos Gazelle v1.1.0 Release Notes

## Major New Features

- **ARM64 Compatibility** - Full ARM64 architecture compatibility
- **End-to-End Payment Demonstration** - Complete payment flow from a customer in a Mifos Tenant (Greenbank)  to a customer in another Mifos Tenant (Bluebank)  using PHEE, Mifos X, and vNext
- **Enhanced Observability** - Includes Camunda workflows with Camunda Operate
- **Reduced Memory Utilization** - All components now require less than 24GB memory
- **Default tenants greenbank and bluebank automatically configured** - for MifosX and PaymentHub EE 
- **Automatic demonstration data is generated and synchronised** - across all components (see the script in src/utils/data-loading directory)
- **recent version of the k9s kubernetes utility automatically installed** - in ~/local/bin/k9s 


## Noteable changes
- greenbank and bluebank (testing toolkit endpoints) are no longer automatically deployed, having been replaced by the configured customers and tenants in the Mifos core banking.
- a number of paymenthub EE components have been moved to SpringBoot 2.6.x and to JDK 17 for improved future maintenance
- PaymentHub EE dependant libraries e.g. ph-ee-connector-common have been now published to Mifos JFrog Artifactory 
- helm charts and BPMN diagrams under ph-ee-env-labs helm charts are  no longer used for configuring Paymenthub EE which simplifies depoyment and maintenance. 
---

## MifosX Components

### Fineract: v1.11.0
- Image built outside of Mifos infrastructure
- Exact history and status difficult to determine

### Mifos Web App
- **Version**: `dockerhub openmf/web-app:dev-dc1f82e`
- Image built outside of Mifos infrastructure
- Exact history and status difficult to determine

---

## PaymentHub EE Components (-gazelle-1.1.0)

> **Repository naming:** component names below use the `ph-ee-*` prefix that was standard for the
> v1.1.0 release and are left unchanged for historical accuracy. Many of these repos have since been
> renamed to a `paymenthub-ee-*` prefix — see the mapping table in
> [PHEE-RELEASE-HISTORY.md](PHEE-RELEASE-HISTORY.md#repository-naming-ph-ee---paymenthub-ee-) for
> current names.

### Core Components

**ph-ee-env-template: v1.13.0-gazelle-1.1.0**
- Base version: v1.13.0
- Reference: [v1.13.0 Release Notes](https://mifos.gitbook.io/docs/payment-hub-ee/release-notes/v1.13.0)

**ph-ee-connector-channel: v1.11.0-gazelle-1.1.0**
- Base version: v1.11.0

**ph-ee-importer-rdbms: v1.13.1-gazelle-1.1.0**
- Base version: v1.13.1

**ph-ee-operations-app: v1.17.1-gazelle-1.1.0**
- Base version: v1.17.1

**ph-ee-zeebe-ops: v1.4.0-gazelle-1.1.0**
- Base version: v1.4.0

**ph-ee-bulk-processor: v1.12.1-gazelle-1.1.0**
- Base version: v1.12.1
- Part of the `connector_bulk` subchart of the `ph-ee-engine` helm parent chart

**ph-ee-connector-bulk: v1.1.0**
- Part of the `ph-ee-connector` subchart of the `ph-ee-engine` helm parent chart

**ph-ee-notifications: v1.4.0-gazelle-1.1.0**
- Base version: v1.4.0

**ph-ee-connector-ams-mifos: v1.7.0-gazelle-v1.1.0**
- Base version: v1.7.0

**ph-ee-identity-account-mapper: v1.6.0-gazelle-1.1.0**
- Base version: v1.6.0

**ph-ee-connector-mock-payment-schema: v1.6.0-gazelle-1.1.0**
- Base version: v1.6.0

**ph-ee-integration-test: v1.6.0-gazelle-1.1.0**
- Base version: v1.6.2

### Master Branch Components

**ph-ee-operations-web: gazelle-1.1.0**
- Base: master branch
- Unlike most other PHEE components (based on PaymentHub EE v1.13.0), this component is based on master and is several commits ahead

**ph-ee-connector-mojaloop-java: gazelle-v1.1.0**
- Base: master branch
- Unlike most other PHEE components (based on PaymentHub EE v1.13.0), this component is several commits ahead of master

### Common Components

**ph-ee-connector-common: v1.8.1-gazelle**
- Base version: v1.8.1
- No functional updates in gazelle version
- Available in Mifos JFrog artifactory repository
- Migrated to JDK17
- Other PHEE components updated to use this version where Java and Spring Boot versions allow
- Additional versions available at: http://mifos.jfrog.io

---

## Components Not Currently Deployed

The following components are not deployed in Mifos Gazelle 1.1.0 and do not yet have ARM images published:

- **ph-ee-importer-es**: v1.14.0
- **ph-ee-connector-slcb**: v1.5.0
- **ph-ee-exporter**: v1.2.0
- **ph-ee-connector-ams-paygops**: v1.6.1
- **ph-ee-connector-ams-pesa**: v1.3.1
- **ph-ee-connector-mpesa**: v1.7.0
- **ph-ee-connector-gsma-mm**: v1.3.0
- **message-gateway**: v1.2.0
- **ph-ee-vouchers**: v1.3.0, v1.3.1
- **ph-ee-connector-crm**: v1.1.0
- **ph-ee-bill-pay**: v1.1.0
- **ph-ee-env-labs**: Not used in Gazelle 1.1.0