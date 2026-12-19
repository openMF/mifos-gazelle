# Mifos Gazelle
[![Mifos](https://img.shields.io/badge/Mifos-Gazelle-blue)](https://github.com/openMF/mifos-gazelle)

> Mifos Gazelle is a Mifos Digital Public Infrastructure as a Solution (DaaS) deployment tool v2.0.0 — March 2026.
> Deploys MifosX (core banking), Payment Hub EE (payment orchestration), and Mojaloop vNext Beta1 (payment switch) on Kubernetes with a single command.

## Quick Start

Latest Stable Release (Ubuntu/Linux):
```bash
git clone --branch main https://github.com/openMF/mifos-gazelle.git
cd mifos-gazelle
sudo ./setup-env.sh -e local -u $USER   # one-time: k3s, tools, /etc/hosts
./run.sh -m deploy -a all               # deploy (no sudo needed)
```

See [Deployment Guide](docs/MIFOS-GAZELLE-README.md) for prerequisites and full instructions.

To check that payments work once it's deployed, run `src/utils/batch/verify-payment-flows.py`, or open the optional
console with `.venv/bin/python src/utils/console/gazelle-console.py --open`. It is a local web page that links every
deployed console and runs the payment, batch and voucher scripts. See [Checking a Deployment](docs/TESTING.md).

To also deploy OpenG2P (Government-to-Person payments), enable it in `config/config.ini` and run `./run.sh -m deploy -a openg2p`. With the whole stack up, the PBMS UI runs a full G2P bulk disbursement end to end, from beneficiary registry through Payment Hub into MifosX. See [OpenG2P](docs/OpenG2P/OPENG2P.md) for details.

To deploy OpenSPP (social registry, OpenSPP2 / Odoo 19) run `./run.sh -m deploy -a openspp`. It is off by default and pulls its images, so there is nothing to build on amd64. With the whole stack up, `bash demos/openspp/run_demo.sh` runs an agri subsidy end to end, from OpenSPP through Payment Hub into MifosX. See [OpenSPP](docs/OPENSPP.md) for details.

For Latest Development Release (May not be stable):
```bash
git clone --branch dev https://github.com/openMF/mifos-gazelle.git
cd mifos-gazelle
sudo ./setup-env.sh -e local -u $USER
./run.sh -m deploy -a all
```

## Documentation

| Guide | Contents |
|-------|----------|
| [Deployment Guide](docs/MIFOS-GAZELLE-README.md) | Install, configure, test end-to-end payments, FAQ |
| [Checking a Deployment](docs/TESTING.md) | Run every payment-flow check with one command, or from the optional Gazelle console web page; what each check proves and what isn't covered |
| [Bulk Payment Tools](docs/BULK.md) | Submit/verify G2P batch payments, GovStack mode |
| [GovStack Architecture](docs/GOVSTACK.md) | G2P bulk disbursement design and troubleshooting |
| [OpenG2P](docs/OpenG2P/OPENG2P.md) | Deploy OpenG2P G2P payments (commons, PBMS, social-registry, SPAR, g2p-bridge), the step-by-step bulk disbursement demo, and building OpenG2P images |
| [OpenSPP](docs/OPENSPP.md) | Deploy OpenSPP2 (Odoo 19) social registry: quick start, configuration, first steps and the agri demo |
| [Local Development](docs/LOCALDEV.md) | hostPath mounts for iterating on Payment Hub EE code |
| [vNext Standalone](docs/VNEXT-README.md) | Deploy Mojaloop vNext on its own |
| [Raspberry Pi](docs/RASPBERRY-PI-README.md) | Ubuntu setup on Raspberry Pi 5 |
| [Release Notes](docs/RELEASE-NOTES.md) | v2.0.0 changes and component versions |
| [PHEE Release History](docs/PHEE-RELEASE-HISTORY.md) | reference for PaymentHub EE component versions  |
| [Mastercard CBS](docs/mastercard/MASTERCARD.md) | Cross-border payment connector for Payment Hub EE — overview, integration, and quick start |
| [Mastercard CBS — Operator Guide](docs/mastercard/OPERATOR_DEPLOYMENT_GUIDE.md) | Full config reference, CR spec, operator lifecycle, and troubleshooting |
| [Building Images](docs/BUILDING-IMAGES.md) | Build an image for the host architecture and load it into the cluster |

## Companion Tools

- **[Demo Creator](https://github.com/openMF/mifos-gazelle-demo-creator)** — TUI to author, manage, and deploy Gazelle demos
- **[Demo Runtime](https://github.com/openMF/mifos-gazelle-demo-runtime)** — Web UI to run interactive demos against a live Gazelle deployment

## Additional Resources

- [Contributing Guidelines](CONTRIBUTING.md)
- [License Information](LICENSE)
- [Architecture](ARCHITECTURE.md)
- [Mifos Slack for Release](https://mifos.slack.com) — join the `#mifos-gazelle` channel
- [Mifos Slack for Development](https://mifos.slack.com) — join the `#mifos-gazelle-dev` channel
