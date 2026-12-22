#!/usr/bin/env bash
# core.sh -- functions that are core to the deployer script(s)

#------------------------------------------------------
# Function : is_app_running
# Description: Check if the application is deployed by 
# verifying the number of "Ready" pods in a namespace
#------------------------------------------------------
is_app_running() {
    local namespace="$1"
    local min_pods=2
    
    # Validate inputs
    [[ -z "$namespace" ]] && {
        log_with_verbose_check "$debug" error "Namespace missing: namespace=$namespace"
        return 1
    }
    
    # Debug: Print namespace and minimum pods
    log_with_verbose_check "$debug" debug "Checking for at least $min_pods pods, all Ready, in namespace $namespace"
    
    # Check if namespace exists
    local namespace_check
    namespace_check=$(kubectl get namespace "$namespace" -o name 2>/dev/null)
    local namespace_exit_code=$?
    log_with_verbose_check "$debug" debug "Namespace check exit code: $namespace_exit_code, output: [$namespace_check]"
    [[ $namespace_exit_code -ne 0 ]] && {
        log_with_verbose_check "$debug" error "Namespace $namespace does not exist or is inaccessible"
        return 1
    }
    
    local raw_output
    raw_output=$(kubectl get pod -n "$namespace" --no-headers -o wide 2>/dev/null)
    local exit_code=$?

    # Strip any lines that look like debug/command echo (e.g., "DEBUG Running as ...")
    local pod_list
    pod_list=$(echo "$raw_output" | grep -vE '(DEBUG|kubectl)' || true)

    # Count total pods and ready pods
    local total_pods ready_count
    total_pods=$(echo "$pod_list" | grep -c '^')
    # Modified to count pods where READY column shows all containers ready (e.g., 1/1, 2/2)
    # Match patterns like 1/1, 2/2, etc. where both numbers are the same and non-zero
    ready_count=$(echo "$pod_list" | awk '{split($2,a,"/"); if(a[1]==a[2] && a[1]>0) print}' | grep -c '^')

    # Debug: Print kubectl exit code, pod list, total pods, and ready count
    log_with_verbose_check "$debug" debug "kubectl exit code: $exit_code, pod list: [$pod_list], total pods: $total_pods, ready pods: $ready_count"

    log_with_verbose_check "$debug" "$DEBUG" "is_app_running($namespace): total_pods=$total_pods, ready_count=$ready_count, min_pods=$min_pods"
    
    # Check if command failed
    [[ $exit_code -ne 0 ]] && {
        log_with_verbose_check "$debug" error "Failed to retrieve pods in namespace $namespace"
        return 1
    }
    
    # Check if there are enough pods and all are Ready
    if [[ $total_pods -ge $min_pods && $ready_count -ge $min_pods ]]; then
        log_with_verbose_check "$debug" debug "Found $total_pods pods, all Ready, in namespace $namespace, meeting minimum of $min_pods"
        return 0
    else
        log_with_verbose_check "$debug" debug "Check failed: $total_pods pods, $ready_count Ready, in namespace $namespace (requires at least $min_pods pods, all Ready)"
        return 1
    fi
} # end of is_app_running

wait_for_pods_ready() {
    local namespace="$1"
    local timeout="${2:-600}"
    local elapsed=0
    local interval=15
    local stable_count=0

    log_step "Waiting for $namespace pods to stabilise"

    while true; do
        if [ "$elapsed" -ge "$timeout" ]; then
            log_warn "Timed out after ${timeout}s waiting for $namespace pods"
            return 1
        fi

        local pod_output not_ready
        if pod_output=$(kubectl get pods -n "$namespace" --no-headers 2>/dev/null); then
            not_ready=$(echo "$pod_output" | awk '{split($2,a,"/"); if(a[1]!=a[2] || a[1]==0) print}')
            if [[ -n "$pod_output" && -z "$not_ready" ]]; then
                stable_count=$((stable_count + 1))
                log_with_verbose_check "$debug" "$DEBUG" "All pods ready — stable count: $stable_count/3"
                [ "$stable_count" -ge 3 ] && break
            else
                stable_count=0
                log_with_verbose_check "$debug" "$DEBUG" "Pods missing or not ready — waiting ${interval}s..."
            fi
        else
            stable_count=0
            log_with_verbose_check "$debug" "$DEBUG" "Failed to query $namespace pods — waiting ${interval}s..."
        fi

        sleep "$interval"
        elapsed=$((elapsed + interval))
    done
    log_ok
}
#------------------------------------------------------------------------------
# Function : start_port_forward
# Description: Starts `kubectl port-forward` to a service on a free local port, and
#   waits until it's listening. For services that have no ingress (GAZ-387), such as
#   zeebe-ops. Sets PORT_FORWARD_PID and PORT_FORWARD_PORT; stop it with
#   stop_port_forward.
# Parameters:
#   $1 - Namespace
#   $2 - Service name
#   $3 - Service port
#------------------------------------------------------------------------------
start_port_forward() {
  local namespace="$1" service="$2" port="$3"
  local out
  out=$(mktemp)
  kubectl port-forward -n "$namespace" "svc/$service" ":$port" > "$out" 2>&1 &
  PORT_FORWARD_PID=$!
  PORT_FORWARD_PORT=""
  local i
  for i in $(seq 1 30); do
    PORT_FORWARD_PORT=$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9]*\) .*/\1/p' "$out" | head -1)
    [[ -n "$PORT_FORWARD_PORT" ]] && break
    kill -0 "$PORT_FORWARD_PID" 2> /dev/null || break
    sleep 1
  done
  rm -f "$out"
  if [[ -z "$PORT_FORWARD_PORT" ]]; then
    stop_port_forward
    return 1
  fi
}

stop_port_forward() {
  [[ -n "$PORT_FORWARD_PID" ]] && kill "$PORT_FORWARD_PID" 2> /dev/null
  wait "$PORT_FORWARD_PID" 2> /dev/null
  PORT_FORWARD_PID=""
}

#------------------------------------------------------------------------------
# Function : ensure_console_auth
# Description: Makes sure <namespace> has the gazelle-console-auth secret that the
#   console ingresses (Kibana, Elasticsearch, Redpanda console, mongo-express,
#   Zeebe Operate, MinIO console) use for NGINX basic auth (GAZ-387: they were open
#   to anyone who could reach the ingress). An existing secret is kept, so the
#   password survives a redeploy of the apps. Otherwise the credentials come from
#   another namespace's secret, then from config.ini [general] console_username /
#   console_password, and last from a generated password.
# Parameters:
#   $1 - Namespace
#------------------------------------------------------------------------------
ensure_console_auth() {
  local namespace="$1"
  local secret="gazelle-console-auth"
  kubectl get secret "$secret" -n "$namespace" > /dev/null 2>&1 && return 0

  local username password other
  for other in "$INFRA_NAMESPACE" "$PH_NAMESPACE"; do
    [[ -z "$other" || "$other" == "$namespace" ]] && continue
    if kubectl get secret "$secret" -n "$other" > /dev/null 2>&1; then
      username=$(kubectl get secret "$secret" -n "$other" -o jsonpath='{.data.username}' | base64 -d)
      password=$(kubectl get secret "$secret" -n "$other" -o jsonpath='{.data.password}' | base64 -d)
      break
    fi
  done
  if [[ -z "$password" ]]; then
    username="${console_username:-admin}"
    password="${console_password:-$(openssl rand -base64 18 | tr -dc 'A-Za-z0-9' | head -c 20)}"
  fi

  # NGINX reads the "auth" key: an htpasswd line (apr1, which openssl makes on Linux and macOS)
  local htpasswd_line
  htpasswd_line="${username}:$(openssl passwd -apr1 "$password")"
  kubectl create secret generic "$secret" -n "$namespace" \
    --from-literal=auth="$htpasswd_line" \
    --from-literal=username="$username" \
    --from-literal=password="$password" > /dev/null
}

#------------------------------------------------------------------------------
# Function : create_ingress_secret
# Description: Creates a self-signed TLS cert with multiple SANs and stores it as a Kubernetes secret.
# Parameters:
#   $1 - Namespace
#   $2 - Primary domain name (CN)
#   $3 - Secret name
#   $4 - Comma-separated SAN list (optional) - e.g. "ops.example.com,api.example.com,*.example.com"
#------------------------------------------------------------------------------
create_ingress_secret() {
    local namespace="$1"
    local primary_domain="$2"
    local secret_name="$3"
    local sans="$4"
    local key_dir="$k8s_user_home/.ssh"

    local san_config="DNS.1 = $primary_domain"
    local index=2
    if [[ -n "$sans" ]]; then
        IFS=',' read -ra san_list <<< "$sans"
        for san in "${san_list[@]}"; do
            san=$(echo "$san" | xargs)
            san_config="${san_config}"$'\n'"DNS.${index} = ${san}"
            ((index++))
        done
    fi

    log_step "Creating TLS secret '$secret_name' ($((index-1)) SANs) "
    log_with_verbose_check "$debug" "$DEBUG" "SANs:\n$san_config"

    if [[ -z "$k8s_user_home" ]]; then
        log_failed "create_ingress_secret: k8s_user_home is unset"
        return 1
    fi

    if ! mkdir -p "$key_dir"; then
        log_failed "create_ingress_secret: could not create $key_dir"
        return 1
    fi

    # X.509 CN field is limited to 64 characters; truncate if needed.
    # SANs handle actual hostname matching — CN is informational only.
    local cn="${primary_domain:0:64}"

    if ! openssl genrsa -out "$key_dir/$primary_domain.key" 2048 >/dev/null 2>&1; then
        log_failed "openssl genrsa failed for $primary_domain"
        return 1
    fi
    chmod 600 "$key_dir/$primary_domain.key"

    # Write OpenSSL config to a temp file (process substitution is non-seekable;
    # openssl reads the config multiple times and fails silently with <(...))
    local config_file
    if ! config_file=$(mktemp /tmp/openssl-san-XXXXXX.conf); then
        log_failed "create_ingress_secret: could not create temporary OpenSSL config"
        return 1
    fi

    cat > "$config_file" <<EOF
[req]
distinguished_name=req_distinguished_name
x509_extensions=v3_req
prompt=no

[req_distinguished_name]
CN=$cn

[v3_req]
subjectAltName=@alt_names
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth

[alt_names]
${san_config}
EOF

    if ! openssl req -x509 -new -nodes \
        -key "$key_dir/$primary_domain.key" \
        -sha256 -days 365 \
        -out "$key_dir/$primary_domain.crt" \
        -subj "/CN=$cn" \
        -extensions v3_req \
        -config "$config_file" >/dev/null 2>&1; then
        rm -f "$config_file"
        log_failed "openssl req failed for $primary_domain"
        return 1
    fi
    rm -f "$config_file"

    if [[ ! -s "$key_dir/$primary_domain.key" || ! -s "$key_dir/$primary_domain.crt" ]]; then
        log_failed "Generated key or certificate is empty for $primary_domain"
        return 1
    fi

    chmod 644 "$key_dir/$primary_domain.crt"

    if ! openssl x509 -in "$key_dir/$primary_domain.crt" -noout -text | grep -q "Subject Alternative Name"; then
        log_warn "Certificate created but no SANs found for $primary_domain"
    fi

    if kubectl -n "$namespace" create secret tls "$secret_name" \
        --cert="$key_dir/$primary_domain.crt" \
        --key="$key_dir/$primary_domain.key" \
        --dry-run=client -o yaml 2>/dev/null | kubectl apply -f - >/dev/null 2>&1; then
        log_ok
    else
        log_failed "kubectl create secret tls '$secret_name'"
        return 1
    fi
}


#------------------------------------------------------------------------------
# Function : manage_elastic_secrets
# Description: Creates or deletes Elasticsearch related Kubernetes secrets.
#              On create, generates a self-signed certificate and packages it
#              as a PKCS12 file using only openssl — no external repo required.
# Parameters:
#   $1 - Action: "create" or "delete"
#   $2 - Namespace where the secrets are managed
#------------------------------------------------------------------------------
manage_elastic_secrets() {
    local action="$1"
    local namespace="$2"
    local password="XVYgwycNuEygEEEI0hQF"

    # Verify input parameters
    if [ -z "$action" ] || [ -z "$namespace" ]; then
        log_error "Missing required parameters (action, namespace)"
        return 1
    fi

    local temp_dir
    temp_dir=$(mktemp -d -p "/tmp" "elastic_secrets_XXXXXX") || { log_error "Failed to create temporary directory"; return 1; }
    chmod 700 "$temp_dir" || { log_error "Failed to set permissions on $temp_dir"; rm -rf "$temp_dir"; return 1; }

    if [ "$action" = "create" ]; then
        # Generate a self-signed CA certificate and package as PKCS12
        if ! openssl req -x509 -newkey rsa:2048 \
                -keyout "$temp_dir/key.pem" \
                -out "$temp_dir/cert.pem" \
                -days 3650 -nodes \
                -subj "/CN=elastic-ca" >/dev/null 2>&1; then
            log_error "Failed to generate self-signed certificate"
            rm -rf "$temp_dir"
            return 1
        fi
        if ! openssl pkcs12 -export \
                -out "$temp_dir/elastic-certificates.p12" \
                -inkey "$temp_dir/key.pem" \
                -in "$temp_dir/cert.pem" \
                -passout pass: >/dev/null 2>&1; then
            log_error "Failed to create elastic-certificates.p12"
            rm -rf "$temp_dir"
            return 1
        fi
        chmod 600 "$temp_dir/elastic-certificates.p12" "$temp_dir/key.pem" "$temp_dir/cert.pem" || { log_error "Failed to set permissions on generated cert files"; rm -rf "$temp_dir"; return 1; }

        # Convert certificates
        if ! openssl pkcs12 -nodes -passin pass:'' -in "$temp_dir/elastic-certificates.p12" -out "$temp_dir/elastic-certificate.pem" >/dev/null 2>&1; then
            log_error "Failed to convert p12 to pem"
            rm -rf "$temp_dir"
            return 1
        fi
        if ! openssl x509 -outform der -in "$temp_dir/elastic-certificate.pem" -out "$temp_dir/elastic-certificate.crt" >/dev/null 2>&1; then
            log_error "Failed to convert pem to crt"
            rm -rf "$temp_dir"
            return 1
        fi

        if ! chmod 600 "$temp_dir/elastic-certificate.pem" "$temp_dir/elastic-certificate.crt"; then
            log_error "Failed to set permissions on generated certificate files"
            rm -rf "$temp_dir"
            return 1
        fi

        # Create secrets
        local secret_output
        secret_output=$(kubectl create secret generic elastic-certificates --namespace="$namespace" --from-file="$temp_dir/elastic-certificates.p12" 2>&1)
        if [ $? -ne 0 ]; then
            log_error "Failed to create elastic-certificates secret: $secret_output"
            rm -rf "$temp_dir"
            return 1
        fi

        secret_output=$(kubectl create secret generic elastic-certificate-pem --namespace="$namespace" --from-file="$temp_dir/elastic-certificate.pem" 2>&1)
        if [ $? -ne 0 ]; then
            log_error "Failed to create elastic-certificate-pem secret: $secret_output"
            rm -rf "$temp_dir"
            return 1
        fi

        secret_output=$(kubectl create secret generic elastic-certificate-crt --namespace="$namespace" --from-file="$temp_dir/elastic-certificate.crt" 2>&1)
        if [ $? -ne 0 ]; then
            log_error "Failed to create elastic-certificate-crt secret: $secret_output"
            rm -rf "$temp_dir"
            return 1
        fi

        secret_output=$(kubectl create secret generic elastic-credentials --namespace="$namespace" --from-literal=password="$password" --from-literal=username=elastic 2>&1)
        if [ $? -ne 0 ]; then
            log_error "Failed to create elastic-credentials secret: $secret_output"
            rm -rf "$temp_dir"
            return 1
        fi

        local encryptionkey="MMFI5EFpJnib4MDDbRPuJ1UNIRiHuMud_r_EfBNprx7qVRlO7R"
        secret_output=$(kubectl create secret generic kibana --namespace="$namespace" --from-literal=encryptionkey=$encryptionkey 2>&1)
        if [ $? -ne 0 ]; then
            log_error "Failed to create kibana secret: $secret_output"
            rm -rf "$temp_dir"
            return 1
        fi

        rm -rf "$temp_dir"  # Clean up on success

    elif [ "$action" = "delete" ]; then
        local secrets=("elastic-certificates" "elastic-certificate-pem" "elastic-certificate-crt" "elastic-credentials" "kibana")
        local all_success=true

        for secret in "${secrets[@]}"; do
            local delete_output
            delete_output=$(kubectl delete secret "$secret" --namespace="$namespace" --ignore-not-found=true 2>&1)
            if [ $? -ne 0 ] && [[ ! "$delete_output" =~ "not found" ]]; then
                log_warn "Failed to delete secret $secret: $delete_output"
                all_success=false
            fi
        done

        if [ "$all_success" = false ]; then
            rm -rf "$temp_dir"
            return 1
        fi
        rm -rf "$temp_dir"

    else
        log_error "Invalid action. Use 'create' or 'delete'."
        rm -rf "$temp_dir"
        return 1
    fi
}

#------------------------------------------------------------------------------
# Function to update FQDN in YAML files (Helm values or Kubernetes manifests)
# Example usage:
#   update_fqdn "values.yaml" "hostname.mifos.gazelle.test" "hostname.newdomain.com"
# Note: the k8s .svc.cluster.local addresses are not changed
#------------------------------------------------------------------------------
update_fqdn() {
  local file="$1"
  local old_fqdn="$2"
  local new_fqdn="$3"

  if [[ -z "$file" || -z "$old_fqdn" || -z "$new_fqdn" ]]; then
    log_error "update_fqdn: usage: <file> <old_fqdn> <new_fqdn>"
    return 1
  fi

  if [[ ! -f "$file" ]]; then
    log_error "update_fqdn: file not found: $file"
    return 1
  fi

#   echo "Processing: $file"
#   echo "Replacing:"
#   echo "  - $old_fqdn  →  $new_fqdn"
#   echo "  - *.local → $new_fqdn (excluding *.svc.cluster.local)"
#   echo

  perl -pi -e '
    next if /\.svc\.cluster\.local/;

    s/\b([a-zA-Z0-9.-]+)\.'"$old_fqdn"'\b/$1.'"$new_fqdn"'/g;
  ' "$file"

}

#------------------------------------------------------------------------------
# Function to update all YAML files in a directory structure
# Example:
#   update_fqdn_batch "mydir" "mifos.gazelle.test" "newdomain.com"
#------------------------------------------------------------------------------
update_fqdn_batch() {
    local directory="$1"
    local old_fqdn="$2"
    local new_fqdn="$3"

    find "$directory" -type f \( -name "*.yaml" -o -name "*.yml" \) | while read -r file; do
        #echo "Processing: $file"
        update_fqdn "$file" "$old_fqdn" "$new_fqdn"
        #echo "---"
    done
}

#------------------------------------------------------------------------------
# Domain state tracking — ensures FQDN substitution is idempotent across runs
# even when GAZELLE_DOMAIN changes between deployments.
#
# The last successfully applied domain is stored in config/.last_applied_domain.
# On each run both the canonical baselines AND the previously applied domain are
# replaced, so files already patched with a prior domain are correctly updated.
#------------------------------------------------------------------------------
_domain_state_file() {
    echo "${RUN_DIR:-$HOME/mifos-gazelle}/config/.last_applied_domain"
}

get_last_applied_domain() {
    local f
    f=$(_domain_state_file)
    [ -f "$f" ] && cat "$f"
}

save_applied_domain() {
    echo "$GAZELLE_DOMAIN" > "$(_domain_state_file)"
}

# Replace canonical baselines AND the previously applied domain in a single file.
# Usage: apply_domain_to_file <file> <new_domain>
apply_domain_to_file() {
    local file="$1"
    local new_domain="$2"
    local prev_domain
    prev_domain=$(get_last_applied_domain)

    update_fqdn "$file" "mifos.gazelle.test" "$new_domain"
    update_fqdn "$file" "mifos.gazelle.localhost" "$new_domain"
    update_fqdn "$file" "mifos.gazelle.local" "$new_domain"
    if [ -n "$prev_domain" ] && [ "$prev_domain" != "$new_domain" ]; then
        log_with_verbose_check "$debug" "$DEBUG" "Also replacing previous domain '$prev_domain' → '$new_domain' in $(basename "$file")"
        update_fqdn "$file" "$prev_domain" "$new_domain"
    fi
}

# Replace canonical baselines AND the previously applied domain across a directory tree.
# Usage: apply_domain_to_dir <directory> <new_domain> [extra_old_fqdn]
#   extra_old_fqdn: additional baseline to replace first (e.g. "local" for vNext manifests)
# Canonical baselines: mifos.gazelle.test, mifos.gazelle.localhost, mifos.gazelle.local
apply_domain_to_dir() {
    local directory="$1"
    local new_domain="$2"
    local extra_old_fqdn="${3:-}"
    local prev_domain
    prev_domain=$(get_last_applied_domain)

    [ -n "$extra_old_fqdn" ] && update_fqdn_batch "$directory" "$extra_old_fqdn" "$new_domain"
    update_fqdn_batch "$directory" "mifos.gazelle.test" "$new_domain"
    update_fqdn_batch "$directory" "mifos.gazelle.localhost" "$new_domain"
    update_fqdn_batch "$directory" "mifos.gazelle.local" "$new_domain"
    if [ -n "$prev_domain" ] && [ "$prev_domain" != "$new_domain" ]; then
        log_with_verbose_check "$debug" "$DEBUG" "Also replacing previous domain '$prev_domain' → '$new_domain' in $directory"
        update_fqdn_batch "$directory" "$prev_domain" "$new_domain"
    fi
}

#------------------------------------------------------------------------------
# Standalone function to ensure Helm dependencies are up to date
# Can be called from any function that needs to manage Helm chart dependencies
# Parameters:
#   $1 - Path to the Helm chart directory
#------------------------------------------------------------------------------
ensure_helm_dependencies() {
  local chartPath="$1"
  local chartName
  chartName=$(basename "$chartPath")
  
  log_with_verbose_check "$debug" "$DEBUG" "Ensuring helm dependencies for $chartName"

  if [[ -f "$chartPath/Chart.lock" && -s "$chartPath/Chart.lock" ]]; then
    local expected actual
    expected=$(grep -c "name:" "$chartPath/Chart.lock")
    actual=$(find "$chartPath/charts" -maxdepth 1 -name '*.tgz' 2>/dev/null | wc -l | tr -d '[:space:]')

    if [[ $actual -ge $expected && $expected -gt 0 ]]; then
      # All dependencies already present — nothing to do
      log_with_verbose_check "$debug" "$DEBUG" "helm dependencies for $chartName already present ($actual/$expected), skipping fetch"
      return 0
    fi
  fi

  # Dependencies missing — run helm dep update as the invoking user directly
  # (not via run_as_user/su) so that credential helpers and PATH work correctly
  if ! (cd "$chartPath" && helm dep update); then
    log_with_level "$ERROR" "helm dependency fetch failed for '$chartName'."
    log_with_level "$ERROR" "Try running manually as your normal user:"
    log_with_level "$ERROR" "  cd $chartPath && helm dep update"
    exit 1
  fi
}
