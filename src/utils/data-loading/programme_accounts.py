"""The government programme's accounts at each bank (GAZ-381, PHEE-486).

A programme batch is submitted to the programme's own bank (greenbank). Its CLOSEDLOOP rows are
handed to the bank that holds each payee's account and paid there, on-us, from the programme's
account at that bank. bulk-processor reads these accounts from budget-account.* in its CR
(paymenthub-ee-bulk-processor.yaml); the numbers here must match it.

These are the programme's accounts, not customers: they are not registered as beneficiaries,
and the sample CSVs never pay them.
"""

PROGRAMME_ID = "SocialWelfare"
PROGRAMME_NAME = "Social Welfare"
# The registering institution: the bank the programme submits its batches to
PROGRAMME_BANK = "greenbank"

# tenant -> MSISDN of the programme's account there
PROGRAMME_ACCOUNTS = {
    "greenbank": "0413509790",
    "redbank": "0423509790",
}
# Opening balance of each programme account
PROGRAMME_DEPOSIT = 100000.0

PROGRAMME_MSISDNS = frozenset(PROGRAMME_ACCOUNTS.values())


def is_programme_account(msisdn):
    return msisdn in PROGRAMME_MSISDNS
