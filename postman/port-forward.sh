#!/usr/bin/env bash
# Forwards the PaymentHub services the Postman collection needs but Gazelle doesn't put on an ingress:
#   identity-account-mapper -> http://127.0.0.1:18081  (no authentication, so no ingress: GAZ-366)
#   source-BB stand-in      -> http://127.0.0.1:18082  (receives batch result pushes, GAZ-381)
# Runs until Ctrl-C. Ports match accountMapperUrl / sourceBbUrl in gazelle-local.postman_environment.json.
set -euo pipefail

NAMESPACE="${PH_NAMESPACE:-paymenthub}"
MAPPER_PORT="${MAPPER_PORT:-18081}"
SOURCE_BB_PORT="${SOURCE_BB_PORT:-18082}"

pids=()
stop() { kill "${pids[@]}" 2>/dev/null || true; }
trap stop EXIT INT TERM

forward() {
    echo "kubectl port-forward -n $NAMESPACE $1 $2"
    kubectl port-forward -n "$NAMESPACE" "$1" "$2" &
    pids+=($!)
}

forward svc/paymenthub-ee-account-mapper "$MAPPER_PORT:80"
forward svc/gazelle-source-bb "$SOURCE_BB_PORT:8080"

echo "account-mapper: http://127.0.0.1:$MAPPER_PORT   source-BB: http://127.0.0.1:$SOURCE_BB_PORT   (Ctrl-C to stop)"
wait
