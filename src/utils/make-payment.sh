#!/usr/bin/env bash
set -euo pipefail

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
BLUE='\033[0;34m'
YELLOW='\033[0;33m'
RESET='\033[0m'

# Loop control globals - GAZ-230
VERIFY_MAX_RETRIES=6        # 6 retries x 20s = 2 minutes
VERIFY_SLEEP_INTERVAL=20    # seconds between retries
VERIFY_PAYMENT=false        # set to true with -v flag

# Check for jq - GAZ-230
if ! command -v jq &> /dev/null; then
    echo -e "${RED}Error: 'jq' is not installed.${RESET}"
    echo "This script requires jq to parse API responses for verification."
    echo "Please install it (e.g., 'sudo apt install jq' or 'brew install jq') and try again."
    exit 1
fi

# API Configuration placeholders (will be set after parsing config)
TRANSFER_URL=""
MIFOS_CORE_API=""
MIFOS_AUTH="mifos:password"

usage() {
cat <<EOF
Usage: $0 [-c <config_file>] [-p <payer_msisdn>] [-r <payee_msisdn> | -A <payee_account_number>] [-t <tenant_id>] [-d <payee_dfsp_id>] [-a <amount>] [-v] [-V]
 -c Path to config.ini file (default: ../config/config.ini) [optional]
 -p Payer MSISDN (default: auto-detect first client from payer tenant) [optional]
 -r Payee MSISDN (default: auto-detect first client from payee tenant) [optional]
 -A Payee savings account number instead of an MSISDN (e.g. 000000004): the payee is
    addressed by account number (ACCOUNT_ID), as the data loader registers it [optional]
 -t Platform-TenantId (default: greenbank) [optional]
 -d X-PayeeDFSP-ID (default: bluebank; for a closed-loop tenant such as redbank,
    the tenant itself: it pays only its own customers, on-us) [optional]
 -a Amount, 0-500 (default: asked for, or read from standard input) [optional]
 -v Enable post-payment verification against Mifos X [optional]
 -V Enable debug/verbose mode [optional]
 -h Show this help message

Note: If -p or -r are not provided, the script will automatically query for the
      first available client in the respective tenant.
Verification loop controls (can be overridden as env vars):
      VERIFY_MAX_RETRIES=$VERIFY_MAX_RETRIES        retries before timeout
      VERIFY_SLEEP_INTERVAL=${VERIFY_SLEEP_INTERVAL}s       between retries
      Total timeout: $((VERIFY_MAX_RETRIES * VERIFY_SLEEP_INTERVAL))s
EOF
}

# Function to lookup client name by MSISDN
lookup_client_name() {
    local msisdn="$1"
    local tenant_id="$2"
    local client_type="$3"  # "payer" or "payee" for debugging
    
    echo "🔍 Looking up $client_type for MSISDN: $msisdn in tenant: $tenant_id..." >&2
    
    # Build the curl command
    local curl_cmd="curl -sk -u \"$MIFOS_AUTH\" -H \"Fineract-Platform-TenantId: $tenant_id\" \"$MIFOS_CORE_API/clients?phoneNumber=$msisdn\""
    
    # Show curl command if debug is enabled
    if [[ "$debug" == true ]]; then
        echo -e "${BLUE}DEBUG - Curl command:${RESET}" >&2
        echo "$curl_cmd" >&2
        echo "" >&2
    fi
    
    # Make API call to get client details
    local response
    response=$(curl -sk -u "$MIFOS_AUTH" -H "Fineract-Platform-TenantId: $tenant_id" \
        "$MIFOS_CORE_API/clients?phoneNumber=$msisdn" 2>/dev/null || echo "")
    
    # Show raw response if debugging is enabled
    if [[ "$debug" == true ]]; then
        echo -e "${BLUE}DEBUG - Raw API Response:${RESET}" >&2
        echo "$response" >&2
        echo "" >&2
    fi
    
    if [[ -z "$response" ]] || [[ "$response" == *"error"* ]] || [[ "$response" == *"Authentication"* ]]; then
        echo "Unknown (API Error)"
        return 1
    fi
    
    # Check if response contains any clients
    if [[ "$response" == *"\"totalFilteredRecords\":0"* ]] || [[ "$response" == "[]" ]]; then
        echo "Unknown (Not Found in $tenant_id)"
        return 1
    fi
    
    # Parse JSON to extract display name
    # The API returns clients in pageItems array, find the one matching our MSISDN
    local display_name=""

    # Extract the client object matching our MSISDN
    # Look for displayName that appears before the matching mobileNo
    local json_section=""
    json_section=$(echo "$response" | grep -o "\"displayName\":\"[^\"]*\"[^}]*\"mobileNo\":\"$msisdn\"" | head -n1 || echo "")

    if [[ -n "$json_section" ]]; then
        display_name=$(echo "$json_section" | grep -o '"displayName":"[^"]*"' | sed 's/"displayName":"\([^"]*\)"/\1/')
    fi

    # If that didn't work, fall back to the first displayName (for backward compatibility)
    if [[ -z "$display_name" ]]; then
        display_name=$(echo "$response" | grep -o '"displayName":"[^"]*"' | head -n1 | sed 's/"displayName":"\([^"]*\)"/\1/')
    fi
    
    if [[ "$debug" == true ]]; then
        echo -e "${BLUE}DEBUG - Extracted name: '$display_name'${RESET}" >&2
        echo "" >&2
    fi
    
    if [[ -n "$display_name" ]] && [[ "$display_name" != "null" ]]; then
        echo "$display_name"
        return 0
    else
        echo "Unknown (Name Not Found in $tenant_id)"
        return 1
    fi
}

# Function to get first client MSISDN from tenant (other than an excluded one: an on-us
# payment's payee is at the payer's bank, and mustn't be the payer)
get_first_client_msisdn() {
    local tenant="$1"
    local client_type="$2"  # "payer" or "payee" for logging
    local exclude="${3:-}"

    echo "🔍 Querying first $client_type client in tenant: $tenant..." >&2

    local response
    response=$(curl -sk -u "$MIFOS_AUTH" -H "Fineract-Platform-TenantId: $tenant" \
        "$MIFOS_CORE_API/clients?limit=20&orderBy=id&sortOrder=ASC" 2>/dev/null || echo "")

    if [[ "$debug" == true ]]; then
        echo -e "${BLUE}DEBUG - First client API response:${RESET}" >&2
        echo "$response" >&2
        echo "" >&2
    fi

    if [[ -z "$response" ]] || [[ "$response" == *"error"* ]]; then
        echo "" >&2
        return 1
    fi

    # Extract mobile number from first client in pageItems
    local msisdn
    msisdn=$(echo "$response" | grep -o '"mobileNo":"[^"]*"' | sed 's/"mobileNo":"\([^"]*\)"/\1/' \
        | grep -vxF -- "${exclude:-__none__}" | head -n1)

    if [[ -n "$msisdn" ]] && [[ "$msisdn" != "null" ]]; then
        echo "$msisdn"
        return 0
    else
        echo "" >&2
        return 1
    fi
}

# Function to get Savings Account ID by MSISDN - GAZ-230
function get_savings_account_id() {
    local msisdn="$1"
    local tenant="$2"
    
    # Get Client ID first. Fineract has no phoneNumber filter: the old ?phoneNumber= returned every
    # client, and the first one was taken, so -v checked the bank's first client, not the payee.
    local client_response
    client_response=$(curl -sk -u "$MIFOS_AUTH" -H "Fineract-Platform-TenantId: $tenant" \
        "$MIFOS_CORE_API/clients?limit=1000")

    local client_id
    client_id=$(echo "$client_response" | jq -r --arg m "$msisdn" \
        'first(.pageItems[] | select(.mobileNo == $m) | .id) // empty')

    if [[ -z "$client_id" ]]; then
        return 1
    fi

    # Get Savings Accounts for this Client
    local accounts_response
    accounts_response=$(curl -sk -u "$MIFOS_AUTH" -H "Fineract-Platform-TenantId: $tenant" \
        "$MIFOS_CORE_API/clients/$client_id/accounts")

    # Extract the first active savings account ID
    local account_id
    account_id=$(echo "$accounts_response" | jq -r '.savingsAccounts[0].id // empty')

    if [[ -n "$account_id" ]]; then
        echo "$account_id"
        return 0
    else
        return 1
    fi
}

# Function to get the most recent transaction ID for an account - used to baseline before payment
function get_latest_tx_id() {
    local account_id="$1"
    local tenant="$2"
    local response
    response=$(curl -sk -u "$MIFOS_AUTH" -H "Fineract-Platform-TenantId: $tenant" \
        "$MIFOS_CORE_API/savingsaccounts/$account_id?associations=transactions")
    echo "$response" | jq -r '.transactions[0].id // 0'
}

# Function to verify payment completion - GAZ-230
# $5 baseline_tx_id: transaction ID snapshot taken before the payment was sent;
#    only transactions with id > baseline are considered, preventing false matches
#    when the same amount was transferred previously.
function verify_payment() {
    local account_id="$1"
    local tenant="$2"
    local expected_amount="$3"
    local type="$4"
    local baseline_tx_id="${5:-0}"
    local count=0
    local max_secs=$(( VERIFY_MAX_RETRIES * VERIFY_SLEEP_INTERVAL ))

    while [ $count -lt $VERIFY_MAX_RETRIES ]; do
        local response balance new_tx_id new_tx_amount
        response=$(curl -sk -u "$MIFOS_AUTH" -H "Fineract-Platform-TenantId: $tenant" \
            "$MIFOS_CORE_API/savingsaccounts/$account_id?associations=transactions")

        balance=$(echo "$response" | jq -r '.summary.accountBalance')
        new_tx_id=$(echo "$response" | jq -r --argjson b "$baseline_tx_id" \
            '[.transactions[] | select(.id > $b)] | first | .id // empty')
        new_tx_amount=$(echo "$response" | jq -r --argjson b "$baseline_tx_id" \
            '[.transactions[] | select(.id > $b)] | first | .amount // 0')

        if [[ -n "$new_tx_id" ]] && (( $(echo "$new_tx_amount == $expected_amount" | bc -l 2>/dev/null || echo "$new_tx_amount == $expected_amount" | awk '{print ($1 == $3)}') )); then
            echo -e "\r\033[K  ${GREEN}✓${RESET} $type   balance: ${GREEN}\$$balance${RESET}  last tx: ${GREEN}\$$new_tx_amount${RESET}"
            return 0
        fi

        count=$(( count + 1 ))
        local elapsed=$(( count * VERIFY_SLEEP_INTERVAL ))
        echo -ne "\r\033[K  $type  ${elapsed}s / ${max_secs}s..."
        sleep "$VERIFY_SLEEP_INTERVAL"

    done

    echo -e "\r\033[K  ${RED}✗${RESET} $type  timed out after ${max_secs}s"
    return 1
}

# Defaults
SCRIPT_DIR=$( cd $(dirname "$0") ; pwd )
default_config_dir="$( cd $(dirname "$SCRIPT_DIR")/../config ; pwd )"
default_config_ini="$default_config_dir/config.ini"
config_ini=""  # Will be set after parsing options

payer_msisdn=""  # Will be auto-detected from greenbank tenant if not provided
payee_msisdn=""  # Will be auto-detected from bluebank tenant if not provided
payee_account=""  # -A: address the payee by account number (ACCOUNT_ID) instead
amount=""        # -a: the amount; asked for when not given
tenant_id="greenbank"
payee_dfsp_id=""
# Closed-loop tenants pay only their own customers (GAZ-381): redbank's payee is at redbank.
CLOSED_LOOP_TENANTS="redbank"
debug=false

# Parse options
while getopts ":c:p:r:A:t:d:a:vVh" opt; do
    case $opt in
        c) config_ini="$OPTARG" ;;
        p) payer_msisdn="$OPTARG" ;;
        r) payee_msisdn="$OPTARG" ;;
        A) payee_account="$OPTARG" ;;
        t) tenant_id="$OPTARG" ;;
        d) payee_dfsp_id="$OPTARG" ;;
        a) amount="$OPTARG" ;;
        v) VERIFY_PAYMENT=true ;;
        V) debug=true ;;
        h) usage; exit 0 ;;
        \?) echo "Invalid option: -$OPTARG" >&2; usage; exit 1 ;;
        :) echo "Option -$OPTARG requires an argument." >&2; usage; exit 1 ;;
    esac
done

if [[ -z "$payee_dfsp_id" ]]; then
    if [[ " $CLOSED_LOOP_TENANTS " == *" $tenant_id "* ]]; then
        payee_dfsp_id="$tenant_id"
    else
        payee_dfsp_id="bluebank"
    fi
fi

# Set config file to default if not provided
if [[ -z "$config_ini" ]]; then
    config_ini="$default_config_ini"
fi

# Verify config file exists
if [[ ! -f "$config_ini" ]]; then
    echo -e "${RED}Error: Config file not found: $config_ini${RESET}" >&2
    exit 1
fi

# Show which config file is being used if debug is enabled
if [[ "$debug" == true ]]; then
    echo -e "${BLUE}DEBUG - Using config file: $config_ini${RESET}"
    echo ""
fi

# Read GAZELLE_DOMAIN from config file
GAZELLE_DOMAIN=$(grep GAZELLE_DOMAIN "$config_ini" | cut -d '=' -f2 | tr -d " " )
echo "🔧 GAZELLE_DOMAIN: $GAZELLE_DOMAIN" 

if [[ -z "$GAZELLE_DOMAIN" ]]; then
    echo -e "${RED}Error: GAZELLE_DOMAIN not found in config file: $config_ini${RESET}" >&2
    exit 1
fi

# Set API URLs now that we have the domain
TRANSFER_URL="https://channel.$GAZELLE_DOMAIN/channel/transfer"
MIFOS_CORE_API="http://mifos.$GAZELLE_DOMAIN/fineract-provider/api/v1"

if [[ "$debug" == true ]]; then
    echo -e "${BLUE}DEBUG - GAZELLE_DOMAIN: $GAZELLE_DOMAIN${RESET}"
    echo -e "${BLUE}DEBUG - TRANSFER_URL: $TRANSFER_URL${RESET}"
    echo -e "${BLUE}DEBUG - MIFOS_CORE_API: $MIFOS_CORE_API${RESET}"
    echo ""
fi

# Auto-detect payer MSISDN if not provided
if [[ -z "$payer_msisdn" ]]; then
    echo "🔍 Auto-detecting payer MSISDN from tenant: $tenant_id..."
    set +e
    payer_msisdn=$(get_first_client_msisdn "$tenant_id" "payer")
    detection_status=$?
    set -e
    if [[ $detection_status -ne 0 ]] || [[ -z "$payer_msisdn" ]]; then
        echo -e "${RED}Error: Could not auto-detect payer MSISDN from tenant $tenant_id${RESET}" >&2
        echo -e "${RED}Please ensure clients exist or specify -p <payer_msisdn>${RESET}" >&2
        exit 1
    fi
    echo "✓ Auto-detected payer MSISDN: $payer_msisdn"
    echo ""
fi

# Auto-detect payee MSISDN if not provided
if [[ -n "$payee_account" ]]; then
    if [[ "$VERIFY_PAYMENT" == "true" ]]; then
        echo -e "${RED}Error: -v finds accounts by MSISDN; it can't be used with -A${RESET}" >&2
        exit 1
    fi
    if [[ -n "$payee_msisdn" ]]; then
        echo -e "${RED}Error: give either -r <payee_msisdn> or -A <payee_account_number>, not both${RESET}" >&2
        exit 1
    fi
elif [[ -z "$payee_msisdn" ]]; then
    echo "🔍 Auto-detecting payee MSISDN from tenant: $payee_dfsp_id..."
    set +e
    payee_msisdn=$(get_first_client_msisdn "$payee_dfsp_id" "payee" "$payer_msisdn")
    detection_status=$?
    set -e
    if [[ $detection_status -ne 0 ]] || [[ -z "$payee_msisdn" ]]; then
        echo -e "${RED}Error: Could not auto-detect payee MSISDN from tenant $payee_dfsp_id${RESET}" >&2
        echo -e "${RED}Please ensure clients exist or specify -r <payee_msisdn>${RESET}" >&2
        exit 1
    fi
    echo "✓ Auto-detected payee MSISDN: $payee_msisdn"
    echo ""
fi

# Lookup client names
echo -e "${BLUE}=== Client Lookup ===${RESET}"
set +e  # Temporarily disable exit on error
payer_name=$(lookup_client_name "$payer_msisdn" "$tenant_id" "payer")
payer_lookup_status=$?
set -e  # Re-enable exit on error
if [[ $payer_lookup_status -ne 0 ]]; then
    echo -e "${RED}Error: Unable to find payer with MSISDN $payer_msisdn in tenant $tenant_id${RESET}" >&2
    exit 1
fi

# For payee, we need to determine the correct tenant
# If payee_dfsp_id is different from tenant_id, use payee_dfsp_id as tenant
payee_tenant="$tenant_id"
if [[ "$payee_dfsp_id" != "$tenant_id" ]]; then
    payee_tenant="$payee_dfsp_id"
fi

payee_id_type="MSISDN"
payee_identifier="$payee_msisdn"
if [[ -n "$payee_account" ]]; then
    # addressed by account number: the payer bank's lookup resolves it (ACCOUNT_ID interop identifier)
    payee_id_type="ACCOUNT_ID"
    payee_identifier="$payee_account"
    payee_msisdn="account $payee_account"
    payee_name="(payee by account number)"
else
    set +e  # Temporarily disable exit on error
    payee_name=$(lookup_client_name "$payee_msisdn" "$payee_tenant" "payee")
    payee_lookup_status=$?
    set -e  # Re-enable exit on error
    if [[ $payee_lookup_status -ne 0 ]]; then
        echo -e "${RED}Error: Unable to find payee with MSISDN $payee_msisdn in tenant $payee_tenant${RESET}" >&2
        exit 1
    fi
fi

# Display payment details
echo -e "${BLUE}=== Payment Details ===${RESET}"
echo -e "${YELLOW}Payer:${RESET} $payer_name ($payer_msisdn) [Tenant: $tenant_id]"
echo -e "${YELLOW}Payee:${RESET} $payee_name ($payee_msisdn) [Tenant: $payee_tenant]"
echo -e "${YELLOW}Tenant ID:${RESET} $tenant_id"
echo -e "${YELLOW}Payee DFSP ID:${RESET} $payee_dfsp_id"
echo ""

# The amount: -a, or asked for (or piped in). With no input left, say so: read failing used to end the script
# silently.
valid_amount() { [[ "$1" =~ ^[0-9]+$ ]] && (( $1 >= 0 && $1 <= 500 )); }
if [[ -n "$amount" ]]; then
    if ! valid_amount "$amount"; then
        echo "❌ Invalid amount '$amount'. Give a whole number between 0 and 500." >&2
        exit 1
    fi
else
    while true; do
        read -rp "Enter amount to transfer (0–500): " amount || { echo; echo "❌ No amount given: type one, pipe one in, or use -a <amount>." >&2; exit 1; }
        if valid_amount "$amount"; then
            break
        fi
        echo "❌ Invalid amount. Please enter a number between 0 and 500."
    done
fi

# Display final confirmation
echo ""
echo -e "${BLUE}=== Transfer Summary ===${RESET}"
echo -e "${YELLOW}From:${RESET} $payer_name ($payer_msisdn)"
echo -e "${YELLOW}To:${RESET} $payee_name ($payee_msisdn)"
echo -e "${YELLOW}Amount:${RESET} \$${amount} USD"
echo ""

# Generate unique correlation ID
correlation_id=$(uuidgen)

# Build JSON payload
json_payload=$(cat <<EOF
{
    "payer": {
        "partyIdInfo": {
            "partyIdType": "MSISDN",
            "partyIdentifier": "$payer_msisdn"
        }
    },
    "payee": {
        "partyIdInfo": {
            "partyIdType": "$payee_id_type",
            "partyIdentifier": "$payee_identifier"
        }
    },
    "amount": {
        "amount": $amount,
        "currency": "USD"
    }
}
EOF
)

# Snapshot account state before sending — needed to identify the new transaction uniquely
payer_acc_id=""
payee_acc_id=""
payer_baseline_tx_id=0
payee_baseline_tx_id=0
if [[ "$VERIFY_PAYMENT" == "true" ]]; then
    payer_acc_id=$(get_savings_account_id "$payer_msisdn" "$tenant_id")
    payee_acc_id=$(get_savings_account_id "$payee_msisdn" "$payee_tenant")
    if [[ -z "$payer_acc_id" ]] || [[ -z "$payee_acc_id" ]]; then
        echo -e "${RED}Error: Could not retrieve savings account IDs for verification.${RESET}"
        exit 2
    fi
    payer_baseline_tx_id=$(get_latest_tx_id "$payer_acc_id" "$tenant_id")
    payee_baseline_tx_id=$(get_latest_tx_id "$payee_acc_id" "$payee_tenant")
fi

# Perform cURL POST and capture HTTP status
echo "📤 Sending transfer request..."

# Build the curl command for the transfer
transfer_curl_cmd="curl -sk -w \"\\n%{http_code}\" -X POST \"$TRANSFER_URL\" \
-H \"Platform-TenantId: $tenant_id\" \
-H \"X-PayeeDFSP-ID: $payee_dfsp_id\" \
-H \"X-CorrelationID: $correlation_id\" \
-H \"Content-Type: application/json\" \
-H \"Accept: */*\" \
-d '$json_payload'"

# Show transfer curl command if debug is enabled
if [[ "$debug" == true ]]; then
    echo -e "${BLUE}DEBUG - Transfer curl command:${RESET}"
    echo "$transfer_curl_cmd"
    echo ""
fi

response=$(curl -sk -w "\n%{http_code}" -X POST "$TRANSFER_URL" \
    -H "Platform-TenantId: $tenant_id" \
    -H "X-PayeeDFSP-ID: $payee_dfsp_id" \
    -H "X-CorrelationID: $correlation_id" \
    -H "Content-Type: application/json" \
    -H "Accept: */*" \
    -d "$json_payload")

# Parse response
http_body=$(echo "$response" | sed '$d')
http_code=$(echo "$response" | tail -n1)

# Check status and print result
if [[ "$http_code" == "200" ]]; then
    echo -e "✅ ${GREEN}Transfer accepted (HTTP $http_code)${RESET}"
    echo -e "     Response: $http_body"
    echo ""
    if [[ "$VERIFY_PAYMENT" == "true" ]]; then
        echo -e "${BLUE}=== Payment Verification ===${RESET}"

        if ! verify_payment "$payer_acc_id" "$tenant_id" "$amount" "Payer debit  (${tenant_id} #${payer_acc_id})" "$payer_baseline_tx_id"; then
            echo -e "\n❌ ${RED}Payment validation failed for Payer. Exiting.${RESET}"
            exit 2
        fi

        if ! verify_payment "$payee_acc_id" "$payee_tenant" "$amount" "Payee credit (${payee_tenant} #${payee_acc_id})" "$payee_baseline_tx_id"; then
            echo -e "\n❌ ${RED}Payment validation failed for Payee. Exiting.${RESET}"
            exit 2
        fi
    fi

    echo ""
    if [[ "$VERIFY_PAYMENT" == "true" ]]; then
        echo -e "${GREEN}=== Payment Process Completed ===${RESET}"
        echo -e "${GREEN}✓ \$${amount} USD transferred from $payer_name to $payee_name${RESET}"
    else
        # HTTP 200 means the payment was accepted, not that it was paid: it is processed afterwards, and can still be
        # refused (a closed-loop bank paying another bank's customer, for one)
        echo -e "${GREEN}=== Payment Submitted ===${RESET}"
        echo -e "✓ \$${amount} USD from $payer_name to $payee_name accepted for processing."
        echo -e "  Its outcome is in the Ops UI (transaction $(echo "$http_body" | jq -r '.transactionId // empty' 2>/dev/null)); -v checks both accounts."
    fi
else
    echo -e "❌ ${RED}Transfer failed (HTTP $http_code)${RESET}"
    echo -e "${RED}Response:${RESET} $http_body"
    echo -e "${RED}Note: for payments to be processed successfully Mifos Gazelle needs to be fully deployed.${RESET}"
    exit 1
fi