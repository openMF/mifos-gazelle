#!/usr/bin/env bash
# Verifies all Gazelle ingress endpoints are reachable, plus the services that
# have no ingress (checked through the Kubernetes API server).
# Exits non-zero if any critical endpoint is down — use as a CI gate before
# running make-payment.sh or cucumber tests.
set -uo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
BLUE='\033[0;34m'
RESET='\033[0m'

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
CONFIG_INI="${CONFIG_INI:-$SCRIPT_DIR/../../../config/config.ini}"

if [[ ! -f "$CONFIG_INI" ]]; then
    echo -e "${RED}Error: config.ini not found at $CONFIG_INI${RESET}" >&2
    exit 1
fi

GAZELLE_DOMAIN=$(grep 'GAZELLE_DOMAIN' "$CONFIG_INI" | cut -d'=' -f2 | tr -d ' ')
if [[ -z "$GAZELLE_DOMAIN" ]]; then
    echo -e "${RED}Error: GAZELLE_DOMAIN not set in $CONFIG_INI${RESET}" >&2
    exit 1
fi

PH_NAMESPACE=$(grep '^PH_NAMESPACE' "$CONFIG_INI" | cut -d'=' -f2 | tr -d ' ')
PH_NAMESPACE="${PH_NAMESPACE:-paymenthub}"
INFRA_NAMESPACE="${INFRA_NAMESPACE:-infra}"

TIMEOUT=10   # seconds per request
PASS=0
FAIL=0
WARN=0

# check_endpoint <label> <url> <critical: true|false>
# Passes if HTTP status is 1xx-4xx (service is up and routing).
# Fails on 5xx (app error) or 000 (no connection / timeout).
check_endpoint() {
    local label="$1"
    local url="$2"
    local critical="$3"

    local http_code
    # Use || true so a curl failure doesn't abort the script; %{http_code}
    # still outputs "000" on connection failure before curl exits non-zero.
    http_code=$(curl -sk -o /dev/null -w "%{http_code}" \
        --max-time "$TIMEOUT" --connect-timeout "$TIMEOUT" \
        -L "$url" 2>/dev/null) || true

    report "$label" "$http_code" "$critical"
}

# check_service <label> <namespace> <service:port> <path> <critical: true|false>
# For services with no ingress (account-mapper, GAZ-366): GETs the path through
# the Kubernetes API server's service proxy, so no port-forward is needed.
# Passes when it answers 2xx; kubectl doesn't print the status, so a failure
# is reported as 000.
check_service() {
    local label="$1" namespace="$2" service="$3" path="$4" critical="$5"
    local http_code="000"
    if kubectl get --raw "/api/v1/namespaces/$namespace/services/$service/proxy$path" \
        --request-timeout="${TIMEOUT}s" >/dev/null 2>&1; then
        http_code="200"
    fi
    report "$label" "$http_code" "$critical"
}

# check_protected <label> <url>
# For the consoles behind NGINX basic auth (GAZ-387): without credentials they must
# answer 401, and with the gazelle-console-auth credentials they must be up
# (1xx-4xx). A console that answers without credentials fails CI.
check_protected() {
    local label="$1" url="$2"
    local anonymous with_login user pass
    anonymous=$(curl -sk -o /dev/null -w "%{http_code}" --max-time "$TIMEOUT" "$url" 2>/dev/null) || true
    if [[ "$anonymous" != "401" ]]; then
        printf "  ${RED}[FAIL]${RESET} %-52s HTTP %s without a login (want 401)  ← CRITICAL\n" "$label" "$anonymous"
        FAIL=$((FAIL + 1))
        return
    fi
    user=$(kubectl get secret gazelle-console-auth -n "$INFRA_NAMESPACE" -o jsonpath='{.data.username}' 2>/dev/null | base64 -d)
    pass=$(kubectl get secret gazelle-console-auth -n "$INFRA_NAMESPACE" -o jsonpath='{.data.password}' 2>/dev/null | base64 -d)
    with_login=$(curl -sk -o /dev/null -w "%{http_code}" --max-time "$TIMEOUT" -u "$user:$pass" -L "$url" 2>/dev/null) || true
    # with the login, the console itself must answer (not another 401 or a 5xx)
    if [[ "$with_login" =~ ^[123] ]]; then
        printf "  ${GREEN}[PASS]${RESET} %-52s 401 without a login, HTTP %s with it\n" "$label" "$with_login"
        PASS=$((PASS + 1))
    else
        printf "  ${RED}[FAIL]${RESET} %-52s HTTP %s with the login  ← CRITICAL\n" "$label" "$with_login"
        FAIL=$((FAIL + 1))
    fi
}

# check_no_ingress <label> <namespace> <ingress name>
# For services that must not be published (GAZ-387): fails CI if the ingress exists.
check_no_ingress() {
    local label="$1" namespace="$2" name="$3"
    if kubectl get ingress "$name" -n "$namespace" >/dev/null 2>&1; then
        printf "  ${RED}[FAIL]${RESET} %-52s has an ingress (%s/%s)  ← CRITICAL\n" "$label" "$namespace" "$name"
        FAIL=$((FAIL + 1))
    else
        printf "  ${GREEN}[PASS]${RESET} %-52s no ingress\n" "$label"
        PASS=$((PASS + 1))
    fi
}

# report <label> <http_code> <critical: true|false>
report() {
    local label="$1"
    local http_code="$2"
    local critical="$3"

    # Strip non-digits and force base-10 to avoid octal interpretation of "000"
    local numeric
    numeric=$(( 10#${http_code//[^0-9]/0} ))

    local status="ok"
    if [[ $numeric -eq 0 ]] || [[ $numeric -ge 500 ]]; then
        status="fail"
    fi

    if [[ "$status" == "ok" ]]; then
        printf "  ${GREEN}[PASS]${RESET} %-52s HTTP %s\n" "$label" "$http_code"
        PASS=$((PASS + 1))
    elif [[ "$critical" == "true" ]]; then
        printf "  ${RED}[FAIL]${RESET} %-52s HTTP %s  ← CRITICAL\n" "$label" "$http_code"
        FAIL=$((FAIL + 1))
    else
        printf "  ${YELLOW}[WARN]${RESET} %-52s HTTP %s\n" "$label" "$http_code"
        WARN=$((WARN + 1))
    fi
}

echo ""
echo -e "${BLUE}=== Gazelle Endpoint Verification ===${RESET}"
echo -e "    Domain:  ${GAZELLE_DOMAIN}"
echo -e "    Timeout: ${TIMEOUT}s per request"
echo ""

echo -e "${BLUE}--- Critical (must pass for CI to continue) ---${RESET}"
check_endpoint "MifosX UI"                    "https://mifos.${GAZELLE_DOMAIN}"                          true
check_endpoint "vNext Admin UI"               "http://vnextadmin.${GAZELLE_DOMAIN}"                       true
check_endpoint "PHEE Operations Web"          "https://ops.${GAZELLE_DOMAIN}"                             true
check_endpoint "PHEE Channel Connector"       "https://channel.${GAZELLE_DOMAIN}"                         true
check_endpoint "PHEE Operations App (API)"    "https://ops-bk.${GAZELLE_DOMAIN}/actuator/health"          true
check_service  "PHEE Identity Account Mapper" "$PH_NAMESPACE" "paymenthub-ee-account-mapper:80" "/actuator/health" true
check_service  "PHEE Zeebe Ops"               "$PH_NAMESPACE" "paymenthub-ee-zeebe-ops:8080" "/actuator/health" true

echo ""
echo -e "${BLUE}--- Consoles: basic auth (GAZ-387) ---${RESET}"
check_protected "Elasticsearch"               "http://elasticsearch.${GAZELLE_DOMAIN}"
check_protected "Kibana"                      "http://kibana.${GAZELLE_DOMAIN}"
check_protected "Mongo Express"               "http://mongoexpress.${GAZELLE_DOMAIN}"
check_protected "Redpanda Console"            "http://redpanda-console.${GAZELLE_DOMAIN}"
check_protected "Minio Console"               "http://minio-console.${GAZELLE_DOMAIN}"
check_protected "Zeebe Operate"               "http://zeebe-operate.${GAZELLE_DOMAIN}"

echo ""
echo -e "${BLUE}--- Not published (GAZ-387) ---${RESET}"
check_no_ingress "Account Mapper"             "$PH_NAMESPACE" paymenthub-ee-account-mapper
check_no_ingress "Zeebe Ops"                  "$PH_NAMESPACE" paymenthub-ee-zeebe-ops
check_no_ingress "Connector Bulk"             "$PH_NAMESPACE" paymenthub-ee-connector-bulk
check_no_ingress "AMS Mifos Connector"        "$PH_NAMESPACE" paymenthub-ee-connector-ams-mifosx
check_no_ingress "Minio S3 API"               "$PH_NAMESPACE" minio
check_no_ingress "Zeebe Gateway"              "$PH_NAMESPACE" paymenthub-infra-zeebe-gateway

echo ""
echo -e "${BLUE}--- Informational (reported but do not block CI) ---${RESET}"
check_endpoint "PHEE Bulk Processor"          "https://bulk-processor.${GAZELLE_DOMAIN}"                  false
# Not critical: OpenSPP is optional and off by default, so it is often not deployed.
check_endpoint "OpenSPP"                      "https://openspp.${GAZELLE_DOMAIN}/web/login"               false
check_endpoint "PHEE Mojaloop Connector"      "https://mojaloop.${GAZELLE_DOMAIN}"                        false
check_endpoint "PHEE Channel GSMA"            "https://channel-gsma.${GAZELLE_DOMAIN}"                    false
check_endpoint "vNext FSPIOP API"             "http://fspiop.${GAZELLE_DOMAIN}"                           false

echo ""
echo -e "${BLUE}=== Summary ===${RESET}"
echo -e "  ${GREEN}Passed:${RESET}   $PASS"
[[ $WARN -gt 0 ]] && echo -e "  ${YELLOW}Warnings:${RESET} $WARN (informational only)"
[[ $FAIL -gt 0 ]] && echo -e "  ${RED}Failed:${RESET}   $FAIL (critical)"
echo ""

if [[ $FAIL -gt 0 ]]; then
    echo -e "${RED}FATAL: $FAIL critical endpoint(s) unreachable.${RESET}"
    echo -e "${RED}Fix the deployment before running make-payment.sh or cucumber tests.${RESET}"
    exit 1
fi

echo -e "${GREEN}All critical endpoints reachable. Safe to proceed.${RESET}"
exit 0
