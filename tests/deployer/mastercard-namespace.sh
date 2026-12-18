#!/usr/bin/env bash

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
RUN_DIR="$repo_root"
tmp_dir="$(mktemp -d)"
KUBECTL_CALLS="$tmp_dir/kubectl-calls"
trap 'rm -rf "$tmp_dir"' EXIT

source "$repo_root/src/deployer/deployer.sh"

kubectl() {
    printf '%s\n' "$*" >> "$KUBECTL_CALLS"
}

check_prerequisites() {
    MASTERCARD_NAMESPACE=mastercard-demo
}

log_section() { :; }
log_with_verbose_check() { :; }
log_step() { :; }
log_ok() { :; }
log_banner() { :; }
create_secrets() { :; }
deploy_operator() { :; }
deploy_connector() { :; }
wait_for_deployment() { :; }
load_supplementary_data() { :; }
generate_mastercard_csv() { :; }
configure_payment_mode() { :; }
verify_deployment() { :; }
sleep() { :; }

deploy_mastercard

if ! grep -Fxq 'create namespace mastercard-demo --dry-run=client -o yaml' "$KUBECTL_CALLS"; then
    echo "Expected Mastercard namespace creation to use mastercard-demo" >&2
    exit 1
fi

if ! grep -Fxq 'label namespace mastercard-demo app.kubernetes.io/part-of=mifos-gazelle app.kubernetes.io/component=mastercard-cbs --overwrite' "$KUBECTL_CALLS"; then
    echo "Expected Mastercard namespace labels to be applied" >&2
    exit 1
fi

echo "Mastercard namespace regression test passed"
