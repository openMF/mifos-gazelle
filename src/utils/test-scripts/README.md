# Test Scripts Directory

## Overview

This directory contains various test scripts that are currently in development. These scripts are not part of the main Mifos Gazelle utilities and should be considered as work in progress. They are stored here for future reference and potential use.

## Warning

**Please note:**
- The scripts in this directory are in **test status**.
- They are **not** used as part of the main Mifos Gazelle utilities.
- These scripts are **work in progress** and may not be fully functional or tested.
- Use these scripts at your own risk.

## Contents

### `add-tenant-live/add-tenant-runtime.sh`
Adds a MifosX tenant to the running Fineract with no restart and no outage, in phases (`preflight`, `create`, `migrate`, `verify`, `jobs`, `cleanup`, `all`). See the script's header for how it works and its settings.

> **Not for production use.** This is a dev/test script for Mifos Gazelle clusters only. It writes directly to Fineract's tenant store and runs Liquibase from a throw-away pod, with no rollback if a phase fails part-way. `cleanup --yes` drops the tenant's database. Don't run it against a production Fineract, or any cluster holding data you need to keep.

### `test-es.sh`
A script to test Elasticsearch operations, including creating an index and adding sample data.

### Usage

To use any of the scripts in this directory, ensure you have the necessary permissions and dependencies installed. Follow the instructions within each script for specific usage details.

## Contribution

If you have improvements or suggestions for these scripts, feel free to contribute by submitting a pull request or opening an issue.

## Disclaimer

These scripts like Mifos Gazelle itself are provided "as is" without any warranty. The Mifos Gazelle team is not responsible for any issues or damages that may arise from using these scripts.

---
