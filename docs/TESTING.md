# Checking a Gazelle deployment

How to see that a deployed Gazelle works: that payments go through, that failures are reported, and what isn't covered.
Every check here runs against the live cluster with Gazelle's own demo banks and customers. Nothing is mocked.

- [Quick start](#quick-start)
- [The Gazelle console (optional web page)](#the-gazelle-console)
- [What each check proves](#what-each-check-proves)
- [Failures and edge cases the checks cover](#failures-and-edge-cases-the-checks-cover)
- [What isn't covered](#what-isnt-covered)
- [When a check fails](#when-a-check-fails)

## Quick start

After `./run.sh -m deploy -a all`:

```bash
source .venv/bin/activate
src/utils/batch/verify-payment-flows.py            # every check, about 10 minutes
src/utils/batch/verify-payment-flows.py --list     # what each check proves
src/utils/batch/verify-payment-flows.py --only vouchers batches
src/utils/batch/verify-payment-flows.py --e2e      # also Payment Hub's e2e suite (about 12 more minutes)
```

It runs the checks below one after another, shows each script's output as it comes, and ends with a table of
what passed. It also writes a report, `/tmp/gazelle-verify-<date>-<time>/REPORT.md`, with every individual check
each script made and its full output. Attach it to a PR or a release check.

Exit status:
- 0: every check passed;
- 1: at least one failed;
- 2: the endpoint check failed, so the rest were skipped. `--keep-going` runs them anyway.

Each check is an ordinary script that you can also run on its own (see the table). A check passes when its script
exits 0.

## The Gazelle console

```bash
.venv/bin/python src/utils/console/gazelle-console.py --open     # http://127.0.0.1:8099
```

An optional local web page with three tabs:

- **Consoles.** Links to every web console Gazelle deployed, with its demo login. The list is read from the
  cluster's ingresses. The consoles are the Ops UI, Zeebe Operate, the vNext admin UI, MifosX, Kibana, MinIO,
  Redpanda, Mongo Express and Keycloak. The tab also shows whether each namespace's pods are ready.
- **Run & check:**
  - make a payment between any two demo banks;
  - submit one of the batch files, in GovStack mode or not;
  - run any check below, or all of them.

  The output streams in, the command line is shown above it, and each check the script reports is ticked off.
  Runs go one at a time, because they share the demo customers' balances.
- **Recent activity.** The latest batches, with paid / failed / ongoing bars, plus transfers and vouchers, read
  from Payment Hub's databases every few seconds. Each batch and transfer links to its workflow in Zeebe Operate,
  so you can watch a payment's path while a script runs.

Stop ends the script and everything it started. Run logs are kept in `~/.cache/gazelle-console`.

It needs only Python 3 and kubectl. It listens on 127.0.0.1 only, because anyone who can reach it can move demo
money. Nothing else in Gazelle depends on it.

## What each check proves

| Check | Script | Proves |
|---|---|---|
| Endpoints answer | `src/utils/test-scripts/verify-endpoints.sh` | Gazelle's main endpoints answer: a critical one that gives a 5xx or no answer fails, an informational one only warns. The consoles answer 401 without their login. The internal services (account-mapper) are up and have no ingress |
| Single payment through the switch | `src/utils/make-payment.sh -t greenbank -d bluebank -a 3 -v` | greenbank pays a bluebank customer through Mojaloop vNext: the payer's Fineract account is debited and the payee's credited |
| Single payment on-us | `src/utils/make-payment.sh -t redbank -d redbank -a 2 -v` | redbank, a closed-loop bank, pays its own customer without the switch |
| Batch payments | `src/utils/batch/verify-batches.py` | Five batch scenarios: Mojaloop and closed loop, GovStack and not, and a programme batch paid on-us at the payee's bank. For each batch:<br>- the payer's bank authorizes it;<br>- its workflow finishes and every transfer in it completes (Payment Hub's records);<br>- the batch's callback reaches the source.<br>account-mapper's GovStack records are read back first. It reads no account balances: the single payments and vouchers do |
| Batch authorization | `src/utils/batch/verify-batch-authorization.py` | The payer's bank says yes to a batch it can fund. It says no, with the reason, for:<br>- insufficient funds;<br>- the wrong currency;<br>- an unknown payer or tenant;<br>- several payers in one batch.<br>A declined batch pays nothing, and the source is told |
| GovStack: unknown payee | `src/utils/batch/verify-govstack-rejections.py` | A payee the account mapper doesn't know is left out, and the others are paid. The source gets `RJCT` / `AC03` naming that payee |
| GovStack: prepayment validation | `src/utils/batch/verify-prepayment-validation.py` | Payment Hub says which rows it would refuse, without paying anything: `AC01` (no account), `AM12` (bad amount), `AC03` (unknown payee), `AM04` (the programme can't fund them) |
| Vouchers | `src/utils/batch/verify-vouchers.py` | A voucher is created (its batch authorized by the payer's bank), then activated, redeemed and paid through the switch. These are refused, and the source is told why:<br>- a second redemption;<br>- an unregistered payee (the voucher stays usable);<br>- a voucher the payer can't afford |
| Payment Hub e2e suite (optional) | `src/utils/test-scripts/run-e2e-suite.sh` | The paymenthub-ee-e2e-tests Cucumber suite (`@gov and not @ext`), run in the cluster. 80 of its 110 scenarios pass on Gazelle 2.1.0; [BULK.md](BULK.md#the-e2e-gov-suite-srcutilstest-scriptsrun-e2e-suitesh) lists the 30 that don't, and why |

The Ops UI login is checked separately: log in at `https://ops.<domain>` as `mifos` / `password` for each tenant
(greenbank, bluebank, redbank).

## Failures and edge cases the checks cover

A payment system has to be right about failures as well as about payments. These are checked on every run, unless marked otherwise:

- **Nothing is paid twice.** A voucher redeemed a second time is refused (vouchers). Each batch row's `request_id`
  pays once per tenant, across batches (see BULK.md). The scripts send fresh IDs, so only the e2e suite's BD-017
  checks that a repeat is refused (`--e2e`).
- **Declined means nothing moves.** A batch the payer's bank declines pays no row (batch authorization 7, 8). A
  voucher the payer can't afford is never created.
- **The source is always told.** Every batch's callback, including declined and partly failed batches, is checked at
  Gazelle's source-BB stand-in, with the counts and the reason codes.
- **Balances, not just status codes.** The single payments and the voucher redemption read both Fineract accounts
  before and after. The batch checks rely on Payment Hub's own records of each transfer.
- **A late answer from the switch** ends a transfer as `UNKNOWN` and waits for an operator's decision; it doesn't
  wait forever (PHEE-477). `verify-batches.py` reports `UNKNOWN` transfers separately.

## What isn't covered

These are in the [release notes](RELEASE-NOTES.md) too:

- **Request-to-pay** (`/channel/collection`) isn't tested on Gazelle 2.1.0. Its payment steps need
  mock-payment-schema, which Gazelle no longer deploys.
- **Bill pay** (Payment Hub EE 2.1.0), **GSMA mobile money** (2.2.0), M-Pesa, SLCB, CRM, P2G and notifications aren't
  run end to end.
- **JSON (`RAW`) batches**: bulk-processor answers `queued` and starts nothing; only CSV batches are processed.
- **`GET /channel/transfer/{id}`** answers 500 on Gazelle (PHEE-557).
- **Mojaloop vNext Beta1's limits:**
  - it accepts a prepare that arrives after its expiry, and a fulfil after expiry still commits the transfer;
  - `GET /transfers` always says `COMMITTED`;
  - an amount below one currency unit stalls its transfers handler ([VNEXT-README](VNEXT-README.md)).
- **Load and soak:** none of the above is a performance test. See `performance-testing/` for the JMeter plan.
- **Security:** the internal service APIs have no authentication of their own, and Gazelle is for demo and testing
  only (release notes).

## When a check fails

1. Look at the failed check's own lines in `REPORT.md`, or its ticks in the console. Each says what it expected and
   what it got.
2. Find the payment under Recent activity in the console, or in the Ops UI. Open its workflow in Zeebe Operate: the
   red element is where it stopped, and its incident says why.
3. `src/utils/k8s-error-summary.py --all` summarises the errors in every pod's log, and
   `src/utils/get-kube-logs.sh` saves the logs themselves.
4. Other things that can cause a failure:
   - Pods not ready. The console's Consoles tab shows which ones.
   - A batch file re-sent with old request IDs.
   - A Payment Hub operator that stopped applying changes. Run
     `kubectl -n paymenthub rollout restart deploy/paymenthub-ee-operator`.
