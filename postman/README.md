# Mifos Gazelle Postman collection

Requests and tests for what `src/utils/make-payment.sh`, `src/utils/batch/submit-batch.py`,
`verify-batches.py` and the data loader do, so you can follow a payment step by step, see what each
component answers, and check the result in the banks' ledgers.

| File | What it is |
|---|---|
| `mifos-gazelle.postman_collection.json` | The collection |
| `gazelle-local.postman_environment.json` | Variables for a local deployment (`mifos.gazelle.test`) |
| `fresh-batch-csvs.sh` | Writes `data/*.csv`: one batch file per scenario, with fresh request_ids |
| `port-forward.sh` | Forwards identity-account-mapper and the source-BB stand-in, which have no ingress |

## Before you start

1. A full deployment with data: `./run.sh -m deploy -a all` (the data loader runs as part of it).
2. Import both JSON files into Postman and select the environment **Gazelle local**.
3. Postman → Settings → General: turn **SSL certificate verification** off (Gazelle's certificates are
   self-signed; every request also sets `strictSSL: false`). Set **Working directory** to this `postman/`
   folder, so the batch requests find `data/*.csv`.
4. For folder 4 (batches): `postman/fresh-batch-csvs.sh` before **every** run. It writes one CSV per
   scenario, each with fresh request_ids, as submit-batch.py does for every submission. bulk-processor
   keys transfers by request_id: a batch that reuses request_ids is counted under an earlier batch or
   never completes.
5. For folder 5 (identity mapper) and the last request of each batch scenario: `postman/port-forward.sh`
   in a terminal, left running.

Run folders 1 to 8 in order with the Collection Runner. Folder 1 sets the payers and payees the rest use.
The status and ledger checks poll (every `pollDelayMs`, up to `maxPolls` times) only in the Runner or
newman. Sent by hand, send them again until they pass.

From the command line (from this folder):

```bash
./fresh-batch-csvs.sh
./port-forward.sh &          # leave running
npx newman run mifos-gazelle.postman_collection.json -e gazelle-local.postman_environment.json \
  --insecure --folder "1. Setup: login and data check" --folder "2. Single payment greenbank → bluebank via Mojaloop (make-payment.sh -v)"
```

The payment and batch folders **move money** between the demo customers (1 USD per single payment; the
sample batches pay 52 USD each). Folder 5 **writes** a test beneficiary (`testBeneficiaryMsisdn`) to
identity-account-mapper.

## Which endpoints to test, and why

### How each component is reached

| Component | Address | Auth |
|---|---|---|
| MifosX / Fineract (the banks' ledgers) | `https://mifos.<domain>/fineract-provider/api/v1` | Basic `mifos:password`, header `Fineract-Platform-TenantId` |
| Channel connector (payment entry point) | `https://channel.<domain>` | none; `Platform-TenantId` |
| Operations API / BFF (what the Ops UI reads) | `https://ops-bk.<domain>/api/v1` | Keycloak bearer token (realm `paymenthub`, client `opsapp`); `Platform-TenantId` |
| bulk-processor (batch entry point) | `https://bulk-processor.<domain>/batchtransactions` | `X-Signature` from the BFF |
| identity-account-mapper | port-forward only, `svc/paymenthub-ee-account-mapper:80` | none (hence no ingress, GAZ-366) |
| source-BB stand-in (batch result receiver) | port-forward only, `svc/gazelle-source-bb:8080` | none |
| Mojaloop vNext switch | `http://fspiop.<domain>` | FSPIOP headers |
| Zeebe Operate (see a workflow's BPMN path) | `https://zeebe-operate.<domain>` | browser |

### The endpoints in the collection

**Login and data (folder 1).** Keycloak `POST /realms/paymenthub/protocol/openid-connect/token` shows how
the BFF is secured and which tenants a login may read. Fineract `GET /clients` per tenant is
submit-batch.py's data check: each bank has customers, and the SocialWelfare programme accounts exist.

**Single payment through the switch (folder 2), as `make-payment.sh -v`.**
- Fineract `GET /clients/{id}/accounts` and `GET /savingsaccounts/{id}?associations=transactions`: find
  the accounts and note their latest transaction before paying.
- Channel `POST /channel/transfer`: starts the payment. HTTP 200 means accepted, not paid.
- BFF `GET /transfers?transactionId=`: the transfer's status in the operations DB, polled until it ends.
- BFF `GET /transfer/{workflowInstanceKey}` and `GET /variables/{transactionId}`: every variable the
  Zeebe workflow set (party lookup, quote, prepare/commit). This is the best way to learn what each step
  did.
- Fineract savings transactions again: the payer was debited and the payee credited. This is the real
  proof that money moved.

**On-us payment in a closed-loop bank (folder 3).** The same calls at redbank, with
`X-PayeeDFSP-ID: redbank`. Shows that redbank pays its own customers without the switch, and that a payee
can be addressed by account number (`ACCOUNT_ID`).

**Batches (folder 4), as `submit-batch.py` and `verify-batches.py`.** Five scenarios: Mojaloop,
closed-loop, both in GovStack mode, and the SocialWelfare programme batch.
- BFF `POST /util/x-signature`: signs `correlationId:tenant:file`.
- bulk-processor `POST /batchtransactions`: submits the CSV with the signature. GovStack mode adds
  `X-Registering-Institution-ID` (payees looked up in identity-account-mapper). The programme batch adds
  `X-Program-ID` (paid from the programme account; CLOSEDLOOP rows handed to redbank and paid on-us).
- BFF `GET /batch/{batchId}?command=aggregate`: verify-batches.py's pass/fail check.
- BFF `GET /batch/detail?batchId=`: one transfer per row.
- source-BB `GET /batches/{correlationId}/callback`: the result bulk-processor pushed to `X-CallbackURL`.

**Identity account mapper (folder 5).** `GET /beneficiaries` and `GET /beneficiaries/{payee}`: who an
institution registered and where each beneficiary is paid. `GET /beneficiary` and `POST /accountLookup`:
the asynchronous GovStack lookups bulk-processor makes (202 now; the answer goes to `X-CallbackURL`
as a PUT). `POST /beneficiary`: registration as the data loader does it, plus the duplicate refusal.

**MifosX interop (folder 6).** `GET /interoperation/parties/MSISDN/{n}`,
`/interoperation/parties/ACCOUNT_ID/{accountNo}` and `/interoperation/accounts/{id}`: how
connector-ams-mifosx turns a phone number or account number into an account.

**vNext (folder 7).** `GET /participants/MSISDN/{n}`: the switch's oracle lookup. FSPIOP is asynchronous:
the switch answers 202 and the result goes to the asking bank's connector, so this only proves the
switch accepted the call.

**Explore (folder 8).** BFF `GET /transfers` and `GET /batches`: the lists behind the Ops UI.

### Known gaps (folder 9: fail today)

These requests fail on Gazelle as deployed on 2026-12-09. Their tests expect correct behaviour, so they
stay red until the cause is fixed. Leave the folder out of full runs.

- Channel `GET /channel/txnState/{correlationId}` (needs a `requestType` header) and
  `GET /channel/transfer/{transactionId}` both answer 500. Channel calls the operations API at
  `http://ops-bk.<domain>/oauth/token`. That host doesn't resolve inside the cluster, and the BFF now
  uses Keycloak instead of `/oauth/token`.
- bulk-processor with a JSON body (`type: raw`) answers 400 "Invalid file structure". It writes the JSON
  to a CSV, and its own file check then rejects that CSV.
- identity-account-mapper sends lookup results as a PUT, which the source-BB stand-in doesn't store. A
  lookup's answer can't be read back from Postman; `kubectl logs -n paymenthub
  deploy/paymenthub-ee-account-mapper` shows the callback's host and status.

## Changing the collection

Edit it in Postman and export it over `mifos-gazelle.postman_collection.json` (Collection v2.1).
