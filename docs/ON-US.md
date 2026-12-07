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

- **`CLOSEDLOOP` in a batch file** never goes through the switch. The batch is split by payee bank, and each contracted bank pays its own customers on-us from the programme's account there. This is being reworked under PHEE-486. The closed-loop CSV (`bulk-gazelle-closedloop-4.csv`) pays redbank's own customers.
- **GovStack batches** take the payee's bank from identity-account-mapper. Each payer registers the customers it pays:
  - greenbank registers its own and bluebank's;
  - redbank registers only its own.
- **A payee the mapper doesn't know** is left out and the rest are paid. It counts as a failed transaction in the batch's figures, and the batch status push to the source lists it (`numberOfFailedCases`, `failedAccountLookups` with `RJCT` / `AC03`). `src/utils/batch/verify-govstack-rejections.py` checks all of this.
- **Batch authorization** is switched off in Gazelle until the payer bank authorizes batches itself (PHEE-493).
- **Batch status pushes** go to Gazelle's source-BB stand-in (`gazelle-source-bb` in the paymenthub namespace). It replaces mock-payment-schema's receiver; `GET /batches/<correlation id>/callback` shows the last push for a batch.

## Components this needs

| Component | Branch / change |
|---|---|
| connector-ams-mifosx | the `onus-transfer` worker (PHEE-486); all three tenants configured, redbank `closed-loop`, the tenants' time zone |
| connector-channel | greenbank, redbank and bluebank run `PayerFundTransfer` (CR `SPRING_APPLICATION_JSON`) |
| connector-mojaloop | ILP addresses of any length (PHEE-502), so banks other than bluebank can receive through the switch |
| bulk-processor | rejected payees in the callback (PHEE-542) |
| importer, bff | rejected payees counted in the batch's figures (PHEE-542) |

The data loader also:
- maps Fineract's "Liability Transfer" financial activity, without which Fineract refuses account transfers;
- registers numbers with the switch through its FSPIOP participants API.
