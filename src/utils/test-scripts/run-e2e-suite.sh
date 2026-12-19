#!/usr/bin/env bash
# run-e2e-suite.sh: run the paymenthub-ee-e2e-tests Cucumber suite against this Gazelle cluster (GAZ-380).
#
# The suite calls Payment Hub's in-cluster services and receives their callbacks on a WireMock server inside the
# test JVM, so it runs in a pod in the Payment Hub namespace, with a Service in front of that WireMock. This script
# creates the pod and the Service, copies the suite's source in, runs it with Gazelle's service addresses and
# tenants, copies the reports out under /tmp, and removes the pod and the Service.
#
# It replaces copy-report-from-pod.sh, which only copied reports out of a hand-built pod.
#
# What runs where: GovStack API conformance (the @gov scenarios) lives in the e2e suite; Gazelle's own scripts
# (verify-batches.py, verify-vouchers.py ...) check that the deployed Gazelle works and that its loaded data is right.

set -euo pipefail

TAGS='@gov and not @ext'
NAME_FILTER=""
SOURCE_DIR=""
REPO="https://github.com/openMF/paymenthub-ee-e2e-tests.git"
BRANCH="dev"
NAMESPACE="paymenthub"
RUNNER="gazelle-e2e-runner"
IMAGE="eclipse-temurin:21-jdk"
KEEP=false
OUT_DIR="/tmp/gazelle-e2e-$(date +%Y%m%d-%H%M)"
EXTRA_ENV=()

usage() {
  cat <<EOF
Usage: $(basename "$0") [options]

Runs the paymenthub-ee-e2e-tests suite in a pod in the cluster and copies its reports out.

Options:
  -t TAGS     Cucumber tag expression (default: '$TAGS')
  -n NAME     only scenarios whose name matches this regex (cucumber.filter.name), e.g. 'PV-00'
  -s DIR      run the suite from this local clone of paymenthub-ee-e2e-tests
              (default: a fresh clone of $REPO, branch $BRANCH)
  -b BRANCH   branch to clone when -s isn't given (default: $BRANCH)
  -e KEY=VAL  extra environment variable for the suite, overriding the Gazelle defaults below; repeatable
  -o DIR      where the reports go (default: /tmp/gazelle-e2e-<date>-<time>)
  -N NS       Payment Hub namespace (default: $NAMESPACE)
  -k          keep the runner pod and Service afterwards (for a re-run, or to look around)
  -h          this help

Gazelle defaults passed to the suite (override with -e):
  CALLBACK_URL        http://$RUNNER.<ns>.svc.cluster.local:53013  (the suite's WireMock, through the Service)
  CHANNEL_*           http://paymenthub-ee-connector-channel:8443  (Gazelle serves the channel on 8443)
  BILL_PAY_CONTACTPOINT  http://paymenthub-ee-p2g:8080
  OPERATIONS_APP_AUTH_ENABLED  true (Gazelle's bff wants a login)
  MOCK_PAYMENT_SCHEMA_CONTACTPOINT  connector-ams-mifosx, Gazelle's batch authorizer (no mock is deployed)
  tenants             paymentbb1=redbank, paymentbb2=greenbank, payerfsp=greenbank,
                      payeefsp1/3=bluebank, payeefsp2=redbank, the default tenant greenbank

Exit status: the suite's (non-zero when a scenario fails), or 2 for a setup problem.
Example: $(basename "$0") -t '@gov and not @ext' -o /tmp/gov-run
EOF
}

while getopts "t:n:s:b:e:o:N:kh" opt; do
  case $opt in
    t) TAGS=$OPTARG ;;
    n) NAME_FILTER=$OPTARG ;;
    s) SOURCE_DIR=$OPTARG ;;
    b) BRANCH=$OPTARG ;;
    e) EXTRA_ENV+=("$OPTARG") ;;
    o) OUT_DIR=$OPTARG ;;
    N) NAMESPACE=$OPTARG ;;
    k) KEEP=true ;;
    h) usage; exit 0 ;;
    *) usage; exit 2 ;;
  esac
done

command -v kubectl >/dev/null || { echo "kubectl not found" >&2; exit 2; }
kubectl get namespace "$NAMESPACE" >/dev/null 2>&1 || { echo "namespace $NAMESPACE not found: is Payment Hub deployed?" >&2; exit 2; }

WORK=$(mktemp -d)
cleanup() {
  rm -rf "$WORK"
  if [[ $KEEP == false ]]; then
    kubectl -n "$NAMESPACE" delete pod "$RUNNER" --ignore-not-found --wait=false >/dev/null 2>&1 || true
    kubectl -n "$NAMESPACE" delete service "$RUNNER" --ignore-not-found >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

# --- the suite's source ------------------------------------------------------
if [[ -n $SOURCE_DIR ]]; then
  [[ -f $SOURCE_DIR/settings.gradle && -d $SOURCE_DIR/integration-test ]] \
    || { echo "$SOURCE_DIR isn't a paymenthub-ee-e2e-tests clone" >&2; exit 2; }
  SRC=$(cd "$SOURCE_DIR" && pwd)
  echo "Suite: $SRC ($(git -C "$SRC" rev-parse --short HEAD 2>/dev/null || echo 'not a git clone'))"
else
  echo "Suite: cloning $REPO ($BRANCH)"
  git clone -q --depth 1 --branch "$BRANCH" "$REPO" "$WORK/src"
  SRC=$WORK/src
  echo "  at $(git -C "$SRC" rev-parse --short HEAD)"
fi
tar -C "$SRC" --exclude=./.git --exclude=./.gradle --exclude='./*/build' --exclude=./build \
    --exclude=./integration-test/cucumber-report --exclude=./integration-test/cucumber.json -czf "$WORK/suite.tgz" .

# --- the runner pod and its Service ------------------------------------------
kubectl -n "$NAMESPACE" delete pod "$RUNNER" --ignore-not-found >/dev/null
kubectl -n "$NAMESPACE" apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Service
metadata:
  name: $RUNNER
  labels: {app: $RUNNER}
spec:
  selector: {app: $RUNNER}
  ports: [{name: wiremock, port: 53013, targetPort: 53013}]
---
apiVersion: v1
kind: Pod
metadata:
  name: $RUNNER
  labels: {app: $RUNNER}
spec:
  restartPolicy: Never
  containers:
    - name: runner
      image: $IMAGE
      command: ["sleep", "infinity"]
      ports: [{containerPort: 53013}]
      resources:
        requests: {cpu: 500m, memory: 1Gi}
        limits: {memory: 3Gi}
EOF
echo "Waiting for pod $RUNNER ..."
kubectl -n "$NAMESPACE" wait --for=condition=Ready "pod/$RUNNER" --timeout=300s >/dev/null
kubectl -n "$NAMESPACE" cp "$WORK/suite.tgz" "$RUNNER:/tmp/suite.tgz"
kubectl -n "$NAMESPACE" exec "$RUNNER" -- sh -c 'mkdir -p /work && tar -xzf /tmp/suite.tgz -C /work'

# --- the run -----------------------------------------------------------------
CHANNEL="http://paymenthub-ee-connector-channel:8443"
ENVS=(
  "CALLBACK_URL=http://$RUNNER.$NAMESPACE.svc.cluster.local:53013"
  "CHANNEL_CONNECTOR_CONTACTPOINT=$CHANNEL"
  "CHANNEL_BASE_URL=$CHANNEL"
  "BILL_PAY_CONTACTPOINT=http://paymenthub-ee-p2g:8080"
  # Gazelle's bff wants a login (the suite's default is none)
  "OPERATIONS_APP_AUTH_ENABLED=true"
  # Gazelle deploys no mock-payment-schema (GAZ-392): its batch authorizer is the payer's bank
  "MOCK_PAYMENT_SCHEMA_CONTACTPOINT=http://paymenthub-ee-connector-ams-mifosx:80"
  "DEFAULTS_TENANT=greenbank"
  "TENANTCONFIG_TENANTS_PAYMENTBB1=redbank"
  "TENANTCONFIG_TENANTS_PAYMENTBB2=greenbank"
  "TENANTCONFIG_TENANTS_PAYERFSP=greenbank"
  "TENANTCONFIG_TENANTS_PAYEEFSP1=bluebank"
  "TENANTCONFIG_TENANTS_PAYEEFSP2=redbank"
  "TENANTCONFIG_TENANTS_PAYEEFSP3=bluebank"
  "${EXTRA_ENV[@]}"
)
GRADLE_ARGS=(":integration-test:test" "--no-daemon" "--continue" "-Dcucumber.filter.tags=$TAGS")
[[ -n $NAME_FILTER ]] && GRADLE_ARGS+=("-Dcucumber.filter.name=$NAME_FILTER")

echo "Running: ./gradlew ${GRADLE_ARGS[*]}"
status=0
kubectl -n "$NAMESPACE" exec "$RUNNER" -- env "${ENVS[@]}" sh -c 'cd /work && chmod +x gradlew && ./gradlew "$@"' \
    gradlew "${GRADLE_ARGS[@]}" || status=$?

# --- the reports -------------------------------------------------------------
mkdir -p "$OUT_DIR"
for path in integration-test/cucumber.json integration-test/cucumber-report integration-test/build/cucumber-report.html \
            integration-test/build/cucumber-report.json integration-test/build/cucumber.xml integration-test/build/reports; do
  kubectl -n "$NAMESPACE" cp "$RUNNER:/work/$path" "$OUT_DIR/$(basename "$path")" >/dev/null 2>&1 || true
done

if [[ -f $OUT_DIR/cucumber.json ]]; then
  python3 - "$OUT_DIR/cucumber.json" <<'PY'
import json, sys
features = json.load(open(sys.argv[1]))
results = {}
for feature in features:
    for element in feature.get("elements", []):
        if element.get("type") != "scenario":
            continue
        steps = element.get("steps", [])
        statuses = {s.get("result", {}).get("status") for s in steps}
        verdict = "failed" if "failed" in statuses else "passed" if statuses <= {"passed"} else "skipped/undefined"
        results.setdefault(verdict, []).append(f'{feature.get("uri", "").split("/")[-1]}: {element.get("name")}')
total = sum(len(v) for v in results.values())
print(f"\nScenarios: {total}; " + ", ".join(f"{k} {len(v)}" for k, v in sorted(results.items())))
for name in results.get("failed", [])[:40]:
    print(f"  ✗ {name}")
PY
fi
echo "Reports: $OUT_DIR"
[[ $KEEP == true ]] && echo "Kept pod $RUNNER and its Service (delete them with: kubectl -n $NAMESPACE delete pod,service $RUNNER)"
exit $status
