# On-us payments and the closed-loop bank

How Mifos Gazelle routes a payment between its three banks (GAZ-381, PHEE-486). This replaces the earlier "closedloop" demo, in which redbank paid bluebank's customers through mock-payment-schema and no money moved.

## The rule

A payment's route depends on where the payee banks, not on the batch file:

| Payee | Route | Money |
|---|---|---|
| A customer of the payer's own bank | **On-us:** one atomic account transfer in the payer's Fineract (it can be between branches) | moves inside the bank |
| A customer of another bank | **Off-us:** through the Mojaloop vNext switch | moves between banks |
| A customer of another bank, paid by a closed-loop bank | **Refused:** "<bank> pays only its own customers, and the payee is not one" | nothing moves |

The payer bank's flow, `PayerFundTransfer`, decides. It looks for the payee in its own Fineract first (connector-ams-mifosx's `onus-transfer-<bank>` worker). If the payee isn't found there, the payment goes through the switch, unless the bank is closed-loop.

## The three banks

| Bank | Role |
|---|---|
| **greenbank** | Pays its own customers on-us and everyone else through Mojaloop. 6 clients: the first is the demo payer. |
| **redbank** | The **closed-loop** bank: it pays only its own customers, on-us, and isn't registered with the switch. 4 clients, two of them in a second branch ("Redbank North Branch"). |
| **bluebank** | Mostly a receiving bank (12 clients). It pays through `PayerFundTransfer` too. |

No bank pays through mock-payment-schema any more.

## Addressing a payee

A payee can be addressed by:
- **MSISDN** (phone number), as before;
- **account number:** the Fineract savings account number, e.g. `000000004`. The data loader registers both as Fineract interop identifiers.

```bash
src/utils/make-payment.sh -t redbank -a 5                  # pays a redbank customer, on-us
src/utils/make-payment.sh -t greenbank -a 5 -v             # pays a bluebank customer through Mojaloop, checks both accounts
src/utils/make-payment.sh -t redbank -A 000000004 -a 5     # pays redbank's account 000000004, on-us
src/utils/make-payment.sh -t redbank -d bluebank -a 5      # accepted, then refused: redbank is closed-loop
```

## Batches

- **`CLOSEDLOOP` in a batch file** never goes through the switch. Submitted by redbank, `bulk-gazelle-closedloop-4.csv` pays redbank's own customers on-us.
- **A government programme's batch** (PHEE-486) is submitted to the programme's bank, greenbank, with `X-Registering-Institution-ID: greenbank` and `X-Program-ID: SocialWelfare`:
  - every row is paid from the programme's account, not the payer in the file;
  - its `CLOSEDLOOP` rows are split by the payee's bank and handed to that bank (redbank), which pays them on-us from the programme's account there;
  - before the hand-off, greenbank's bulk-processor asks redbank's connector-ams-mifosx whether each payee's account is open and whether the programme's account there covers the rows. A payee without a usable account is left out (`AC01`/`AC04`/`AC06`); a programme that can't cover the rows has the whole hand-off refused (`AM04`); both count as failed in the programme batch.
  - The programme batch on greenbank shows every row's outcome, including the rows redbank paid.

  | Programme account | Bank | Opening balance |
  |---|---|---|
  | `0413509790` | greenbank | 100,000.00 USD |
  | `0423509790` | redbank | 100,000.00 USD |

  The data loader opens them (`src/utils/data-loading/programme_accounts.py`); bulk-processor's CR names them (`BUDGETACCOUNT_*`). They are never registered as beneficiaries, and the sample CSVs never pay them.

  ```bash
  src/utils/batch/submit-batch.py -f src/utils/batch/bulk-gazelle-closedloop-4.csv --tenant greenbank \
      --govstack --registering-institution greenbank --program SocialWelfare
  ```
- **GovStack batches** take the payee's bank from identity-account-mapper. Each payer registers the customers it pays:
  - greenbank registers its own, bluebank's, and redbank's (for the programme);
  - redbank registers only its own.
- **A payee the mapper doesn't know** is left out and the rest are paid. It counts as a failed transaction in the batch's figures, and the batch status push to the source lists it (`numberOfFailedCases`, `failedAccountLookups` with `RJCT` / `AC03`). `src/utils/batch/verify-govstack-rejections.py` checks all of this.
- **Batch authorization** is on: before paying, the payer's bank (connector-ams-mifosx) checks that the payer's account is active, in the batch's currency and holds the batch total (PHEE-493). A batch it declines ends at Batch Failed. `src/utils/batch/verify-batch-authorization.py` checks this.
- **Batch status pushes** go to Gazelle's source-BB stand-in (`gazelle-source-bb` in the paymenthub namespace). It replaces mock-payment-schema's receiver; `GET /batches/<correlation id>/callback` shows the last push for a batch.

## Components this needs

| Component | Branch / change |
|---|---|
| connector-ams-mifosx | the `onus-transfer` worker (PHEE-486); all three tenants configured, redbank `closed-loop`, the tenants' time zone |
| connector-channel | greenbank, redbank and bluebank run `PayerFundTransfer` (CR `SPRING_APPLICATION_JSON`) |
| connector-mojaloop | ILP addresses of any length (PHEE-502), so banks other than bluebank can receive through the switch |
| bulk-processor | rejected payees in the callback (PHEE-542); the programme's hand-off, its checks and de-duplication (PHEE-486) |
| connector-bulk | hands a programme's sub-batch to the paying bank and brings back each row's outcome (PHEE-486) |
| importer, bff | rejected payees counted in the batch's figures (PHEE-542); the paying bank's outcomes recorded in the programme batch (PHEE-486) |

The data loader also:
- maps Fineract's "Liability Transfer" financial activity, without which Fineract refuses account transfers;
- registers numbers with the switch through its FSPIOP participants API.
