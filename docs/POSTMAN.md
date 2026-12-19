# Postman collection for Mifos Gazelle

Gazelle's Postman collection is in [`postman/`](../postman/). Its [README](../postman/README.md) says how to import it, which settings to change in Postman, how to run it with newman, and what each folder checks.

It covers what `src/utils/make-payment.sh`, `src/utils/batch/submit-batch.py`, `verify-batches.py` and the data loader do: single payments, batches, the identity account mapper and the vNext lookups. You can follow a payment step by step and check the result in the banks' ledgers.

In short:

1. Deploy with data: `./run.sh -m deploy -a all`.
2. Import `postman/mifos-gazelle.postman_collection.json` and `postman/gazelle-local.postman_environment.json`, and select the environment **Gazelle local**.
3. Turn off SSL certificate verification in Postman's settings (Gazelle's certificates are self-signed), and set the working directory to `postman/`.
4. Before each batch run, run `postman/fresh-batch-csvs.sh`, which writes CSVs with fresh request_ids.

The hosts your machine needs are listed in [Accessing Deployed Applications](MIFOS-GAZELLE-README.md#accessing-deployed-applications-dpgs).

The older Payment Hub collection from the retired `ph-ee-env-template` repository, and its `postman_setup.sh`, are no longer part of Gazelle.

For scripted checks of the same flows, see [TESTING.md](TESTING.md).
