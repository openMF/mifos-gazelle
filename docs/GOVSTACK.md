# GovStack G2P Bulk Disbursement Architecture

## Document Purpose

This document explains the GovStack Government-to-Person (G2P) bulk disbursement architecture as implemented in mifos-gazelle, based on the official GovStack specification and the actual codebase implementation.

**Key References:**
- GovStack Spec: [Payments Building Block, bulk disbursement](https://govstack.gitbook.io/bb-payments)
- Implementation: Payment Hub EE (PHEE) components in this repository

---

## Table of Contents

1. [Architecture Overview](#architecture-overview)
2. [Understanding Payment Modes and Tenants](#understanding-payment-modes-and-tenants)
3. [How GovStack Mode Works](#how-govstack-mode-works)
4. [Payer Account Configuration](#payer-account-configuration)
5. [Component Details](#component-details)
6. [Tenant Configuration](#tenant-configuration)
7. [Workflow Comparison](#workflow-comparison)
8. [How to Run G2P Successfully](#how-to-run-g2p-successfully)
9. [Troubleshooting](#troubleshooting)

---

## Architecture Overview

### GovStack Specification Architecture

According to the official GovStack spec (pages 9-13), the architecture for G2P bulk disbursement is:

```
┌────────────────────────────────────────────────────────┐
│  GOVERNMENT ENTITY (e.g., Social Welfare Ministry)     │
│  - Treasury Single Account (TSA)                       │
│  - Registration Building Block (beneficiary lists)     │
└──────────────────┬─────────────────────────────────────┘
                   │
                   │ (2) Bulk Payment Batch
                   │ (RegisteringInstID, ProgramID, CSV)
                   ▼
┌────────────────────────────────────────────────────────┐
│  PAYMENTS BUILDING BLOCK (Payment Hub)                 │
│  ┌──────────────────────────────────────────────────┐  │
│  │  Account Mapper (Identity Account Mapper)        │  │
│  │  - Pre-validates beneficiaries                   │  │
│  │  - Identifies payee FSPs                         │  │
│  │  - Returns bankingInstitutionCode                │  │
│  └──────────────────────────────────────────────────┘  │
│  ┌──────────────────────────────────────────────────┐  │
│  │  Bulk Processor                                  │  │
│  │  - De-bulks by receiving institution             │  │
│  │  - Creates sub-batches per payee FSP             │  │
│  └──────────────────────────────────────────────────┘  │
└──────────────────┬─────────────────────────────────────┘
                   │
                   │ (3) De-bulked Sub-batches
                   │ (grouped by Payee FSP)
                   ▼
┌────────────────────────────────────────────────────────┐
│  PAYER FSP (Payer Bank - e.g., greenbank/redbank)      │
│  - Holds government settlement account                 │
│  - Participant in payment switch/scheme                │
└──────────────────┬─────────────────────────────────────┘
                   │
                   │ (4) Clearing Instructions
                   │ (per scheme rules)
                   ▼
┌────────────────────────────────────────────────────────┐
│  PAYMENT SWITCH / SCHEME (Switch-Agnostic)             │
│  - Routes to destination FSPs                          │
│  - Handles settlement                                  │
│  - Could be: Mojaloop vNext, National Switch,          │
│    Bilateral, or Direct (closedloop)                   │
│  - GSMA: not yet implemented in Mifos Gazelle v2.0.0   │
└──────────────────┬─────────────────────────────────────┘
                   │
                   │ (5) Individual Credits
          ┌────────┴────────┬────────────────┐
          ▼                 ▼                ▼
    ┌──────────┐      ┌──────────┐    ┌──────────┐
    │ Payee    │      │ Payee    │    │ Payee    │
    │ FSP 1    │      │ FSP 2    │    │ FSP 3    │
    │(bluebank)│      │(redbank) │    │(momo)    │
    └──────────┘      └──────────┘    └──────────┘
```

**Key Principle from GovStack Spec (Page 12-13):**
> "Payments Building Block does not interface directly with the Payment Switch. Payments Building Block interfaces with the Switch/Scheme through a Participant of the Switch/Scheme. The Payer forwards all instructions to the Scheme/Switch."

**CRITICAL:** The GovStack spec does NOT mandate Mojaloop - it is switch-agnostic. The spec only requires:
1. Identity/Account Mapper for validation
2. Batch de-bulking by payee FSP
3. Payer FSP as intermediary to switch
4. Switch type is implementation-specific

---

## Understanding Payment Modes and Tenants

> **Changed (GAZ-381):** closed-loop now means **on-us**. A payment to a customer of the payer's own bank is one
> transfer in that bank's Fineract; redbank is the closed-loop bank that pays only its own customers. Gazelle no
> longer deploys mock-payment-schema or its `minimal_mock_*` workflows (GAZ-392). See [ON-US.md](ON-US.md).

### Tenant Architecture

In mifos-gazelle, we configure three tenant roles:

| Tenant | Role | Database | Use Case |
|--------|------|----------|----------|
| **greenbank** | Payer (Mojaloop) | greenbank schema | Government/payer using Mojaloop switch |
| **redbank** | Payer (closed-loop: pays only its own customers, on-us) | redbank schema | Government/payer whose beneficiaries bank with it |
| **bluebank** | Payee FSP (also pays, through PayerFundTransfer) | bluebank schema | Beneficiary financial institution |

**Key Point:** The tenant you specify when submitting a batch (`--tenant`) determines which **payer** workflows are used, not the switch type.

### Payment Modes in CSV

The `payment_mode` column in the batch CSV determines the **routing mechanism**:

| Payment Mode | Routing | Switch Involved? | Use Case |
|--------------|---------|------------------|----------|
| `CLOSEDLOOP` | Deprecated alias of `MOJALOOP`: each row goes to the payer bank's flow, which pays its own customers on-us | Only for payees at another bank | Batches whose payees bank with the payer |
| `MOJALOOP` | Via Mojaloop vNext switch | YES | Inter-FSP transfers via Mojaloop |
| `GSMA` | Via GSMA mobile money connector | Depends | Mobile money providers — **not yet implemented in Mifos Gazelle v2.0.0 / PHEE mifos-v2.0.0** |

**Critical Understanding:**
- `CLOSEDLOOP` is a routing method, NOT the same as "non-GovStack"
- `CLOSEDLOOP` can be used WITH GovStack identity validation
- `MOJALOOP` can be used WITHOUT GovStack identity validation
- These are independent concerns

### How Payment Mode Affects Routing

**Location:** [paymenthub-ee-connector-bulk/.../BatchTransferWorker.java:123-139](https://github.com/openMF/paymenthub-ee-connector-bulk/blob/dev/src/main/java/org/mifos/connector/phee/zeebe/workers/implementation/BatchTransferWorker.java)

```java
if("closedloop".equalsIgnoreCase(paymentMode)){
    // Direct HTTP call to connector-channel
    boolean success = processClosedloopTransfers(transactionList, batchId, debulkingDfspId);
}
else{
    // Create recursive batch back to bulk-processor (e.g., for Mojaloop)
    String batchId = invokeBatchTransactionApi(fileName, updatedCsvData, ...);
}
```

---

## How GovStack Mode Works

### GovStack "Mode" is Header-Driven

**Important:** There is no `govstack.enabled` configuration flag. "GovStack mode" is triggered at runtime by the presence of HTTP headers in the batch submission request. The `--govstack` flag in `submit-batch.py` simply causes those headers to be sent.

**The triggering header:**
```
X-Registering-Institution-ID: greenbank
```

When this header is present, the bulk-processor:
1. Uses the `bulk_processor_account_lookup-{tenant}` BPMN workflow (configured in `bpmns.tenants`)
2. Calls identity-account-mapper to validate all beneficiaries
3. De-bulks the batch by `bankingInstitutionCode` (payee FSP)
4. Looks up the payer account from `budget-account` YAML config (if `X-Program-ID` also present)

Without this header, the `bulk_processor-{tenant}` workflow runs and payer/payee values come from the CSV.

**Code reference:** `paymenthub-ee-bulk-processor/.../ProcessorStartRouteService.java:168-173`
```java
if (!(StringUtils.hasText(registeringInstituteId) && StringUtils.hasText(programId))) {
    // Headers missing — use CSV payer values as-is
    exchange.setProperty(IS_UPDATED, false);
    return;
}
// Headers present — look up payer from budget-account configuration
```

### Two BPMN Workflows

Both workflows are deployed at startup and selected at runtime:

| Workflow | Process ID | Triggered When | Key Tasks |
|----------|-----------|----------------|-----------|
| **Standard** | `bulk_processor-{tenant}` | No GovStack headers | `partyLookup`, `deduplicate` |
| **GovStack** | `bulk_processor_account_lookup-{tenant}` | `X-Registering-Institution-ID` present | `batchAccountLookup`, `batchAccountLookupCallback` |

**File locations:**
- Standard: `orchestration/feel/bulk_processor-DFSPID.bpmn`
- GovStack: `orchestration/feel/bulk_processor_account_lookup-DFSPID.bpmn`

**Configuring which workflow a tenant uses** (in `paymenthub-ee-bulk-processor/src/main/resources/application.yaml`):

GovStack mode uses a **separate key** `batch-transactions-govstack` — the standard `batch-transactions` key is not overwritten:
```yaml
bpmns:
  tenants:
    - id: "greenbank"
      flows:
        batch-transactions: "bulk_processor-{dfspid}"              # Standard (no --govstack)
        batch-transactions-govstack: "bulk_processor_account_lookup-{dfspid}"  # GovStack (--govstack)
```
Both keys are already present in the current configuration — no change is needed to enable GovStack mode for greenbank or redbank.

### Payer vs Payee: Different Sources

| Aspect | Payer (Government/Program) | Payee (Beneficiary/Citizen) |
|--------|---------------------------|----------------------------|
| **Source** | `budget-account` config in `application.yaml` (GovStack mode) OR CSV columns (standard mode) | `identity_account_mapper` database |
| **Lookup Key** | `X-Registering-Institution-ID` + `X-Program-ID` headers | `payeeIdentity` + `registeringInstitutionId` |
| **Auto-discoverable?** | No — must be in CSV or configured | Yes — MSISDN → account via mapper |
| **Changes require restart?** | Yes (config change → JAR rebuild) | No (live DB updates) |

**identity-account-mapper is used ONLY for payee (beneficiary) lookups, never for payer.**

### Valid Combinations

| `--govstack` | `payment_mode` | `--tenant` | Bulk Workflow | Payment Workflow | Use Case |
|-------------|--------------|-----------|--------------|----------------|---------|
| NO | CLOSEDLOOP | redbank | bulk_processor | PayerFundTransfer (on-us) | redbank paying its own customers |
| NO | MOJALOOP | greenbank | bulk_processor | PayerFundTransfer | Multi-FSP via switch |
| YES | CLOSEDLOOP | redbank | bulk_processor_account_lookup | PayerFundTransfer (on-us) | G2P validation, payees at the payer bank, no switch |
| **YES** | **MOJALOOP** | **greenbank** | **bulk_processor_account_lookup** | **PayerFundTransfer** | **TRUE GOVSTACK — recommended** |

---

## Payer Account Configuration

In GovStack mode with `X-Program-ID` header, the payer bank account is looked up from a static YAML configuration (not the database). This removes the need for payer details in the CSV.

### Configuration

**File:** `paymenthub-ee-bulk-processor/src/main/resources/application.yaml` (the defaults). Gazelle sets its own values as `BUDGETACCOUNT_REGISTERINGINSTITUTIONS_0_*` environment variables in `src/deployer/operators/paymenthub/config/cr/paymenthub-ee-bulk-processor.yaml`; change them there, apply with `src/utils/apply-crs.sh`, and the operator restarts bulk-processor.

```yaml
budget-account:
  registeringInstitutions:
    - id: "greenbank"                       # matches X-Registering-Institution-ID header
      programs:
        - id: "SocialWelfare"              # matches X-Program-ID header
          name: "Social Welfare"
          identifierType: "MSISDN"         # MSISDN, ACCOUNT, etc.
          identifierValue: "0413509790"    # Payer phone number (MSISDN) for greenbank
```

**Header → config mapping:**

| HTTP Header | Config Field | Effect |
|-------------|-------------|--------|
| `X-Registering-Institution-ID: greenbank` | `registeringInstitutions[].id` | Selects institution |
| `X-Program-ID: SocialWelfare` | `programs[].id` | Selects program within institution |

When both headers match, `identifierValue` (e.g., `"0413509790"`) is used as the payer identifier. Any payer columns in the CSV are **overwritten** with this value.

**Multiple programs example:**
```yaml
budget-account:
  registeringInstitutions:
    - id: "greenbank"
      programs:
        - id: "SocialWelfare"
          name: "Social Welfare"
          identifierType: "MSISDN"
          identifierValue: "0413509790"    # Payer phone number for SocialWelfare program

        - id: "ChildBenefit"
          name: "Child Benefit Program"
          identifierType: "MSISDN"
          identifierValue: "0413509791"    # Different payer phone number
```

### How to Find Your Payer Identifier

The current configuration uses `identifierType: "MSISDN"`, so `identifierValue` is the payer's mobile number. To find or change it:

**Via MifosX web client:**
1. Open `https://mifos.mifos.gazelle.test`, select tenant `greenbank`
2. Navigate to the government program client → view their mobile number

**Via database:**
```bash
kubectl exec -n infra postgres-0 -- sh -c 'PGPASSWORD="$POSTGRES_PASSWORD" psql -U postgres -d greenbank \
  -c "SELECT id, mobile_no, display_name FROM m_client LIMIT 10;"'
```

### CSV Format

The CSV format is the same in both standard and GovStack modes — payer columns are always required. The `Platform-TenantId` header determines the payer's FSP; `X-Program-ID` (if supplied) overwrites the payer identifier with the value from `budget-account` config.

```csv
id,request_id,payment_mode,payer_identifier_type,payer_identifier,payee_identifier_type,payee_identifier,amount,currency,note
0,uuid1,mojaloop,MSISDN,0413509790,MSISDN,0495822412,250,USD,Sept welfare
1,uuid2,mojaloop,MSISDN,0413509790,MSISDN,0495822413,250,USD,Sept welfare
```

See `src/utils/batch/bulk-gazelle-mojaloop-4.csv` and `src/utils/batch/bulk-gazelle-closedloop-4.csv` for working examples.

---

## Component Details

### 1. Identity Account Mapper

**Purpose (GovStack spec page 7):**
> "The account mapper service identifies the FSP, and exact destination address where the payee's account is used to route payouts to beneficiaries."

**Database:** `identity_account_mapper`

**API:** `POST /api/v1/identity-account-mapper/batch-account-lookup`

**Request:**
```json
{
  "requestID": "batch-001",
  "registeringInstitutionID": "greenbank",
  "beneficiaries": [
    {
      "payeeIdentity": "0495822412",
      "paymentModality": "00"
    }
  ]
}
```

**Response (to callback URL):**
```json
{
  "requestID": "batch-001",
  "registeringInstitutionID": "greenbank",
  "beneficiaries": [
    {
      "payeeIdentity": "0495822412",
      "paymentModality": "00",
      "financialAddress": "000000001",
      "bankingInstitutionCode": "bluebank"
    }
  ]
}
```

- `bankingInstitutionCode` identifies which FSP serves this beneficiary (used for de-bulking)
- `financialAddress` is for reconciliation, not party lookup

### 2. Batch De-bulking (GovStack Requirement)

**Location:** [paymenthub-ee-bulk-processor/.../SplittingRoute.java:74-109](https://github.com/openMF/paymenthub-ee-bulk-processor/blob/dev/src/main/java/org/mifos/processor/bulk/camel/routes/SplittingRoute.java)

**How it works:**
- Original batch: 10 transactions to 3 different FSPs
- After de-bulking: 3 sub-batches (1 per FSP), each processed independently
- Grouping key: `bankingInstitutionCode` from identity-account-mapper response

Enabled when both `isPartyLookupEnabled` and `isBatchAccountLookupEnabled` are true in the GovStack workflow.

### 3. Mojaloop vNext Switch (Optional)

**GovStack does NOT mandate Mojaloop** - any switch/scheme can be used.

**Oracle Registration:**
```
MSISDN: 0495822412 → fspId: "bluebank", currency: "USD"
```

**How Routing Works:**
1. Payer FSP sends transfer request with MSISDN to switch
2. Switch queries oracle: "Which FSP owns this MSISDN?"
3. Oracle responds with FSP ID
4. Switch routes transfer to that FSP's callback URL

### 4. The debulkingDfspid Configuration

**Location:** `paymenthub-ee-bulk-processor/src/main/resources/application.yaml`

```yaml
payment-modes:
  - id: "CLOSEDLOOP"
    type: "BULK"
    endpoint: "bulk_connector_{MODE}-{dfspid}"
    # debulkingDfspid: "greenbank"  # ❌ DO NOT hardcode
```

- When `debulkingDfspid` is null, the submitting tenant is used (correct behavior)
- Hardcoding this causes ALL closedloop batches to use the same tenant workflows

**Code reference:** `paymenthub-ee-bulk-processor/.../InitSubBatchRoute.java:128`
```java
variables.put(DEBULKINGDFSPID,
    mapping.getDebulkingDfspid() == null ? tenantName : mapping.getDebulkingDfspid());
```

---

## Tenant Configuration

### Primary Configuration: Operator ConfigMap

For standard (non-hostPath) deployments, tenant configuration is managed entirely through the shared `ph-ee-config` ConfigMap, defined in `src/deployer/operators/paymenthub/config/cr/00-configmap.yaml` and applied by the PaymentHub Kubernetes operator. Its `.properties` entries are injected as Spring Boot configuration into each component. (This ConfigMap predates the `ph-ee-` → `paymenthub-ee-` repo rename and has intentionally kept its original name.)

> This replaces the older Helm-chart-based configuration (`repos/ph_template/helm/gazelle/...`, cloned from the now-retired `ph-ee-env-template` repo) — that chart is no longer cloned or used by Gazelle.

**Key entries in `00-configmap.yaml`:**

| Entry | Controls |
|------|---------|
| `application-tenants.properties` | BPMN workflow mappings per tenant (bulk-processor and connector-channel) |
| `application-tenantsConnection.properties` | Per-tenant MySQL database connections for operations-app |

**`application-tenants.properties`** — this is the primary entry to edit for tenant workflow configuration:
```properties
# Greenbank — Payer using Mojaloop switch
bpmns.tenants[0].id=greenbank
bpmns.tenants[0].flows.payment-transfer=PayerFundTransfer-{dfspid}
bpmns.tenants[0].flows.batch-transactions=bulk_processor-{dfspid}
bpmns.tenants[0].flows.batch-transactions-govstack=bulk_processor_account_lookup-{dfspid}

# Redbank — Payer, and the closed-loop bank: pays its own customers on-us
bpmns.tenants[1].id=redbank
bpmns.tenants[1].flows.payment-transfer=PayerFundTransfer-{dfspid}
bpmns.tenants[1].flows.batch-transactions=bulk_processor-{dfspid}
bpmns.tenants[1].flows.batch-transactions-govstack=bulk_processor_account_lookup-{dfspid}

# Bluebank — Payee FSP
bpmns.tenants[2].id=bluebank
bpmns.tenants[2].flows.payment-transfer=PayerFundTransfer-{dfspid}
bpmns.tenants[2].flows.batch-transactions=bulk_processor-{dfspid}
```

connector-channel takes its `payment-transfer` flows from `SPRING_APPLICATION_JSON` in its CR
(`paymenthub-ee-connector-channel.yaml`), which replaces the whole tenant list: every tenant runs
`PayerFundTransfer-{dfspid}`. Request-to-pay (`/channel/collection`, `/channel/transactionRequest`) keeps
its existing mapping for greenbank and redbank, `minimal_mock_transfer_request-{dfspid}`, and isn't tested on
Gazelle 2.1.0. That flow's payment steps run on mock-payment-schema, which Gazelle no longer deploys, so a
request starts but doesn't finish.

To add a new tenant or change a workflow mapping, edit `00-configmap.yaml` and re-apply the CRs:
```bash
src/utils/apply-crs.sh --wait
```

> **Note:** When using hostPath mounts for local development, the ConfigMap has no effect — changes must be made to the source YAML files and the JAR rebuilt. See [Applying Configuration Changes](#applying-configuration-changes-hostpath-mounts) below.

---

### Multi-Component Detail (hostPath / Development)

When developing with hostPath mounts, the same configuration must be set in two separate source YAML files. The properties file above corresponds to these YAML equivalents:

### Bulk-Processor Configuration

**File:** `paymenthub-ee-bulk-processor/src/main/resources/application.yaml`

Uses `@ConfigurationProperties` — reads YAML, NOT .properties files.

```yaml
# Tenant list
tenants: "greenbank, bluebank, redbank"

# Workflow mapping per tenant
bpmns:
  tenants:
    - id: "greenbank"
      flows:
        batch-transactions: "bulk_processor-{dfspid}"                          # Standard
        batch-transactions-govstack: "bulk_processor_account_lookup-{dfspid}" # GovStack
    - id: "greenbank-mastercard"
      flows:
        payment-transfer: "MastercardFundTransfer-{dfspid}"
        batch-transactions: "bulk_processor_account_lookup-{dfspid}"
    - id: "redbank"
      flows:
        batch-transactions: "bulk_processor-{dfspid}"                          # Standard
        batch-transactions-govstack: "bulk_processor_account_lookup-{dfspid}" # GovStack
    - id: "bluebank"
      flows:
        batch-transactions: "bulk_processor-{dfspid}"
```

bulk-processor reads only the batch flows; it doesn't start `payment-transfer` itself.

### Connector-Channel Configuration

Gazelle sets connector-channel's flows in its CR, not in the jar: `SPRING_APPLICATION_JSON` in
`paymenthub-ee-connector-channel.yaml` replaces the default tenant list, so this works the same with a local jar.

```yaml
bpmns:
  tenants:
    - id: "greenbank"
      flows:
        payment-transfer: "PayerFundTransfer-{dfspid}"
    - id: "bluebank"
      flows:
        payment-transfer: "PayerFundTransfer-{dfspid}"
    - id: "redbank"
      flows:
        payment-transfer: "PayerFundTransfer-{dfspid}"
```

connector-channel's own `application.yml` still maps redbank and bluebank to Payment Hub's `minimal_mock_*`
flows; Gazelle's CR overrides them.

**Key Point:** The `payment-transfer` workflow is determined by the **payer tenant**, not the `payment_mode` in the CSV.

**Workflow selection logic:** `paymenthub-ee-connector-channel/.../ChannelRouteBuilder.java:304-367`
```java
String tenantId = exchange.getIn().getHeader("Platform-TenantId", String.class);
// tenantId="greenbank" → "PayerFundTransfer-greenbank"
// tenantId="redbank" → "PayerFundTransfer-redbank"
```

### Where to change it

See [Primary Configuration: Operator ConfigMap](#primary-configuration-operator-configmap) above. For standard deployments, `src/deployer/operators/paymenthub/config/cr/00-configmap.yaml` is the single file to edit. Apply it with `src/utils/apply-crs.sh`, then restart the components whose settings changed (they read it at start-up); no JAR rebuild is needed.

### Applying Configuration Changes (local builds)

Only when you change a component's own `application.yaml` defaults and run it from a local JAR ([LOCALDEV.md](LOCALDEV.md)). Settings Gazelle sets in the CRs need only the step above.

```bash
# 1. Edit source YAML files
nano ~/paymenthub-ee-bulk-processor/src/main/resources/application.yaml
nano ~/paymenthub-ee-connector-channel/src/main/resources/application.yml

# 2. Rebuild JARs
cd ~/paymenthub-ee-bulk-processor && ./gradlew bootJar
cd ~/paymenthub-ee-connector-channel && ./gradlew bootJar

# 3. Restart them on the new JARs
python src/utils/localdev/localdev.py --restart --component bulk-processor
python src/utils/localdev/localdev.py --restart --component channel
```

ConfigMap updates alone do NOT work with hostPath mounts.

---

## Workflow Comparison

### PayerFundTransfer-{dfspid} (Mojaloop Switch Routing)

**Used by:** greenbank tenant

**Flow:**
1. Payee User Lookup — Query switch for payee FSP
2. Local Quote — Calculate payer FSP quote
3. Payee Quote — Get quote from payee FSP via switch
4. Payer Block Funds — Reserve funds in payer account
5. Send transfer request — POST to Mojaloop switch `/transfers`
6. Payer Book Funds — Commit/rollback based on response

### On-us payments (closed loop)

`PayerFundTransfer` pays a payee at the payer's own bank on-us first, as one transfer in that bank's Fineract;
redbank's closed-loop batch rows are handed to redbank and paid the same way. See [ON-US.md](ON-US.md). The
`minimal_mock_fund_transfer` workflow, which only simulated a transfer, is no longer deployed (GAZ-392).

---

## How to Run G2P Successfully

### submit-batch.py Flags

```bash
./src/utils/batch/submit-batch.py \
  [-c ~/my-config.ini]              \   # optional; defaults to config/config.ini
  -f <csv-file> \
  --tenant <greenbank|redbank|bluebank> \
  [--govstack] \
  [--registering-institution <id>]  \   # auto-detected from CSV if omitted
  [--program <program-id>]          \   # sends X-Program-ID for budget-account lookup
  [--debug]                             # shows BPMN workflow and payment modes before submit
```

**Decision table:**

| Use case | `--tenant` | `--govstack` | `payment_mode` |
|----------|-----------|-------------|----------------|
| Simple internal test | redbank | NO | CLOSEDLOOP |
| Multi-FSP via Mojaloop | greenbank | NO | MOJALOOP |
| G2P bulk disbursement (recommended) | greenbank | YES | MOJALOOP |
| G2P closedloop (same PH instance only) | redbank | YES | CLOSEDLOOP |

### Option 1: Standard Mode (Simple Testing)

```bash
# Generate CSVs from current Mifos client data
./src/utils/data-loading/generate-example-csv-files.py

# Closedloop — redbank payer, no identity validation
./src/utils/batch/submit-batch.py \
  -f ./src/utils/batch/bulk-gazelle-closedloop-4.csv \
  --tenant redbank

# Mojaloop — greenbank payer, no identity validation
./src/utils/batch/submit-batch.py \
  -f ./src/utils/batch/bulk-gazelle-mojaloop-4.csv \
  --tenant greenbank
```

### Option 2: GovStack Mode with Mojaloop

**Prerequisites:**
```bash
# Ensure identity-account-mapper has beneficiaries
./src/utils/data-loading/generate-mifos-vnext-data.py --regenerate

# Verify registrations
kubectl exec -n paymenthub operationsmysql-0 -- sh -c 'mysql -uroot -p"$MYSQL_ROOT_PASSWORD" identity_account_mapper -e \
  "SELECT id.payee_identity, pmd.institution_code
   FROM identity_details id
   JOIN payment_modality_details pmd ON id.payment_modality_id = pmd.id
   WHERE id.registering_institution_id = \"greenbank\"
   LIMIT 5"'
```

**No configuration change needed** — greenbank already has `batch-transactions-govstack: "bulk_processor_account_lookup-{dfspid}"` in `~/paymenthub-ee-bulk-processor/src/main/resources/application.yaml`. The `--govstack` flag in `submit-batch.py` automatically routes to this workflow via the `X-Registering-Institution-ID` header.

**Submit:**
```bash
# --registering-institution is auto-detected from CSV payees
./src/utils/batch/submit-batch.py \
  -f ./src/utils/batch/bulk-gazelle-mojaloop-4.csv \
  --tenant greenbank \
  --govstack

# With budget-account payer lookup (requires budget-account config in application.yaml)
./src/utils/batch/submit-batch.py \
  -f ./src/utils/batch/bulk-gazelle-mojaloop-4.csv \
  --tenant greenbank \
  --govstack \
  --program SocialWelfare

# Debug mode — shows workflow name, payment modes, institution detection
./src/utils/batch/submit-batch.py \
  -f ./src/utils/batch/bulk-gazelle-mojaloop-4.csv \
  --tenant greenbank \
  --govstack \
  --debug
```

**Expected Flow:**
1. `--registering-institution` auto-detected from CSV payee MSISDNs via identity-account-mapper DB
2. Identity mapper validates all beneficiaries
3. Returns `bankingInstitutionCode` for each (e.g., "bluebank")
4. Batch de-bulked by payee FSP
5. Sub-batches sent to greenbank's PayerFundTransfer workflow
6. Transfers go via Mojaloop switch
7. Switch routes to destination FSPs

### Option 3: GovStack Mode with Closedloop (Limited)

No configuration change needed — redbank already has `batch-transactions-govstack` configured.

```bash
./src/utils/batch/submit-batch.py \
  -f ./src/utils/batch/bulk-gazelle-closedloop-4.csv \
  --tenant redbank \
  --govstack
```

**Limitations:** All beneficiaries must be in the same Payment Hub instance. De-bulking occurs but all sub-batches go to the same system.

---

## Troubleshooting

### Diagnostic Commands

```bash
# Check batch status (each tenant has its own database: greenbank, bluebank, redbank)
kubectl exec -n paymenthub operationsmysql-0 -- sh -c 'mysql -uroot -p"$MYSQL_ROOT_PASSWORD" greenbank -e \
  "SELECT BATCH_ID, TOTAL_TRANSACTIONS, COMPLETED, FAILED, ONGOING, STATUS FROM batches ORDER BY ID DESC LIMIT 3"'

# Check transfer details with FSP mapping
kubectl exec -n paymenthub operationsmysql-0 -- sh -c 'mysql -uroot -p"$MYSQL_ROOT_PASSWORD" greenbank -e \
  "SELECT ID, BATCH_ID, PAYEE_PARTY_ID, PAYEE_DFSP_ID, STATUS
   FROM transfers ORDER BY ID DESC LIMIT 5"'

# Or the console's Recent activity tab (docs/TESTING.md)

# Check bulk-processor logs for de-bulking
kubectl logs -n paymenthub -l app=paymenthub-ee-bulk-processor --tail=100 | grep -i splitting

# Check which workflow was used
kubectl logs -n paymenthub -l app=paymenthub-ee-connector-channel --tail=100 | grep -i "starting workflow"

# Verify identity mapper was called (--govstack submissions)
kubectl logs -n paymenthub -l app=paymenthub-ee-account-mapper --tail=50

# Verify identity mapper has entries for your institution
kubectl exec -n paymenthub operationsmysql-0 -- sh -c 'mysql -uroot -p"$MYSQL_ROOT_PASSWORD" identity_account_mapper -e \
  "SELECT COUNT(*) FROM identity_details WHERE registering_institution_id = \"greenbank\""'
```

### Common Issues

| Symptom | Likely Cause | Solution |
|---------|--------------|----------|
| Batch total = 0 | Identity mapper empty for this institution | Run `generate-mifos-vnext-data.py --regenerate` or submit without `--govstack` |
| All transactions same FSP | Missing vNext oracle registration | Run `generate-mifos-vnext-data.py --regenerate` |
| No sub-batches created | Using `bulk_processor` instead of `bulk_processor_account_lookup` workflow | Check `batch-transactions` config in bulk-processor application.yaml |
| Wrong workflow triggered | Wrong `--tenant` | Verify tenant matches your CSV (redbank for closedloop, greenbank for mojaloop) |
| Auto-detection fails | Payees not in identity-account-mapper | Pass `--registering-institution` explicitly; check mapper has data |
| "No registering institution found for id: X" | `budget-account.registeringInstitutions.id` doesn't match header | Check YAML config matches `X-Registering-Institution-ID` value exactly |

### Tenant Configuration Issues

| Symptom | Likely Cause | Solution |
|---------|--------------|----------|
| "Process definition not found" (412 error) | Tenant missing from `bpmns.tenants[]` in bulk-processor | Add tenant to `~/paymenthub-ee-bulk-processor/src/main/resources/application.yaml`, rebuild JAR |
| PARTY_NOT_FOUND errors | Tenant missing from channel-connector config | Add tenant to `~/paymenthub-ee-connector-channel/src/main/resources/application.yml`, rebuild JAR |
| Wrong workflow triggered despite correct tenant | Hardcoded `debulkingDfspid` in payment-mode config | Remove `debulkingDfspid` from CLOSEDLOOP payment-mode in bulk-processor application.yaml |
| Changes not taking effect | Component runs a local JAR | Rebuild the JAR and `localdev.py --restart --component <name>` |
| Payer account wrong after config change | Pod not restarted | `kubectl delete pod -n paymenthub -l app=paymenthub-ee-bulk-processor` |

### Verifying Payer Configuration

```bash
# Check which clients are in each tenant's Fineract
curl -sk -u mifos:password -H "Fineract-Platform-TenantId: greenbank" \
  "https://mifos.mifos.gazelle.test/fineract-provider/api/v1/clients?limit=1" | \
  jq '.pageItems[0].mobileNo'

# List Fineract savings accounts for payer account lookup
kubectl exec -n infra postgres-0 -- sh -c 'PGPASSWORD="$POSTGRES_PASSWORD" psql -U postgres -d greenbank \
  -c "SELECT id, account_no, client_id FROM m_savings_account LIMIT 10;"'
```

---

## Summary

### Key Takeaways

1. **GovStack Spec is Switch-Agnostic**
   - Does NOT mandate Mojaloop
   - Requires: identity validation, de-bulking, payer FSP intermediary
   - Switch type is implementation choice

2. **GovStack "mode" is header-driven, not a config flag**
   - `X-Registering-Institution-ID` header triggers the GovStack workflow
   - `X-Program-ID` header additionally enables budget-account payer lookup
   - `--govstack` in `submit-batch.py` sends these headers

3. **Three Tenant Roles:**
   - **greenbank** = Mojaloop payer — connector-channel uses `PayerFundTransfer` (routes via vNext switch)
   - **redbank** = closed-loop payer — pays only its own customers, on-us, through `PayerFundTransfer` ([ON-US.md](ON-US.md))
   - **bluebank** = Payee FSP (receives funds)

4. **Payer and Payee have different sources:**
   - Payer → `budget-account` config in application.yaml (GovStack with X-Program-ID) OR CSV columns
   - Payee → identity-account-mapper database (always)

5. **Three independent controls:**
   - `--govstack` = enables identity validation and batch de-bulking
   - `payment_mode` in CSV = routing method (CLOSEDLOOP vs MOJALOOP)
   - `--tenant` = which payer workflows to use

6. **`--registering-institution` is now auto-detected**
   - submit-batch.py queries the identity-account-mapper DB to find the institution
   - Override with `--registering-institution` if needed

### Quick Reference

```bash
# Standard closedloop testing
./src/utils/data-loading/generate-example-csv-files.py
./src/utils/batch/submit-batch.py -f ./src/utils/batch/bulk-gazelle-closedloop-4.csv --tenant redbank

# True GovStack G2P via Mojaloop (registering institution auto-detected)
./src/utils/batch/submit-batch.py -f ./src/utils/batch/bulk-gazelle-mojaloop-4.csv --tenant greenbank --govstack

# GovStack with explicit program/payer account config
./src/utils/batch/submit-batch.py -f ./src/utils/batch/bulk-gazelle-mojaloop-4.csv --tenant greenbank --govstack --program SocialWelfare

# Debug: see which BPMN workflow will fire before submitting
./src/utils/batch/submit-batch.py -f ./src/utils/batch/bulk-gazelle-mojaloop-4.csv --tenant greenbank --govstack --debug
```

---

## File References

### Configuration
- Bulk-processor workflows + budget-account: `paymenthub-ee-bulk-processor/src/main/resources/application.yaml`
- Connector-channel tenants: `paymenthub-ee-connector-channel/src/main/resources/application.yml`
- Gazelle's settings for every component: `src/deployer/operators/paymenthub/config/cr/` (`00-configmap.yaml` and one CR per component)
- Connector-mojaloop switch config: `paymenthub-ee-connector-mojaloop/src/main/resources/application.yml:40`

### BPMN Workflows
- GovStack batch: `orchestration/feel/bulk_processor_account_lookup-DFSPID.bpmn`
- Standard batch: `orchestration/feel/bulk_processor-DFSPID.bpmn`
- Mojaloop transfer: `orchestration/feel/PayerFundTransfer-DFSPID.bpmn`
- On-us transfer: `PayerFundTransfer` pays on-us first ([ON-US.md](ON-US.md))

### Code
- GovStack header processing + payer config lookup: `paymenthub-ee-bulk-processor/.../ProcessorStartRouteService.java:140-213`
- Budget-account config classes: `paymenthub-ee-bulk-processor/.../config/BudgetAccountConfig.java`
- Batch de-bulking: `paymenthub-ee-bulk-processor/.../SplittingRoute.java:74-109`
- Payment mode routing: `paymenthub-ee-connector-bulk/.../BatchTransferWorker.java:123-139`
- Workflow selection (channel): `paymenthub-ee-connector-channel/.../ChannelRouteBuilder.java:304-367`
- Mojaloop switch call: `paymenthub-ee-connector-mojaloop/.../TransferRoutes.java:214-216`

### Test Data / Utilities
- CSV generator: `src/utils/data-loading/generate-example-csv-files.py`
- Batch submitter: `src/utils/batch/submit-batch.py`
- Bulk CSV files: `src/utils/batch/bulk-gazelle-*.csv`
- Data generator: `src/utils/data-loading/generate-mifos-vnext-data.py`

---

**Last Updated:** March 2026
