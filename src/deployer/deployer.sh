#!/usr/bin/env bash
# deployer.sh -- the main Mifos Gazelle deployer script

source "$RUN_DIR/src/deployer/core.sh" || { echo "FATAL: Could not source core.sh. Check RUN_DIR: $RUN_DIR"; exit 1; }
source "$RUN_DIR/src/deployer/vnext.sh" || { echo "FATAL: Could not source vnext.sh. Check RUN_DIR: $RUN_DIR"; exit 1; }
source "$RUN_DIR/src/deployer/mifosx.sh" || { echo "FATAL: Could not source mifosx.sh. Check RUN_DIR: $RUN_DIR"; exit 1; }
source "$RUN_DIR/src/deployer/paymenthub.sh" || { echo "FATAL: Could not source paymenthub.sh. Check RUN_DIR: $RUN_DIR"; exit 1; }
source "$RUN_DIR/src/deployer/mastercard.sh" || { echo "FATAL: Could not source mastercard.sh. Check RUN_DIR: $RUN_DIR"; exit 1; }
source "$RUN_DIR/src/deployer/openg2p.sh" || { echo "FATAL: Could not source openg2p.sh. Check RUN_DIR: $RUN_DIR"; exit 1; }
source "$RUN_DIR/src/deployer/openspp.sh" || { echo "FATAL: Could not source openspp.sh. Check RUN_DIR: $RUN_DIR"; exit 1; }
source "$RUN_DIR/src/utils/helpers.sh" || { echo "FATAL: Could not source helpers.sh. Check RUN_DIR: $RUN_DIR"; exit 1; }

#------------------------------------------------------------
# Description : Deletes K8s namespaces matching a regex pattern.
# Usage : delete_resources_in_namespace_matching_pattern <regex_pattern>
# Example: delete_resources_in_namespace_matching_pattern "app-.*"
#------------------------------------------------------------
delete_resources_in_namespace_matching_pattern() {
    local pattern="$1"
    if [ -z "$pattern" ]; then
        log_error "delete_resources_in_namespace_matching_pattern: pattern argument required"
        exit 1
    fi
        
    # Get all namespaces and filter them locally
    local all_namespaces_output matching_namespaces
    all_namespaces_output=$(kubectl get namespaces -o name 2>&1)
    check_command_execution $? "kubectl get namespaces -o name"
    
    # Filter the output for namespaces matching the pattern, stripping the "namespace/" prefix
    # grep returns 1 if no matches, but we want to continue, hence || true
    matching_namespaces=$(echo "$all_namespaces_output" | grep -E "$pattern" | sed 's/^namespace\///' || true)

    if [ -z "$matching_namespaces" ]; then
        return 0
    fi
    
    local exit_code=0
    # Read the namespaces line by line
    while read -r namespace; do
        # Skip empty lines and 'default' namespace
        if [ -z "$namespace" ] || [[ "$namespace" == "default" ]]; then
            continue
        fi

        # Delete the namespace (this removes all resources within it)
        if ! kubectl delete ns "$namespace" --ignore-not-found=true >> /dev/null 2>&1 ; then
            log_failed "Failed to delete namespace $namespace"
            exit_code=1
        fi
    done <<< "$matching_namespaces"
    
    return $exit_code
}

#------------------------------------------------------------
# Description : Deploys a Helm chart from a local dir to a K8s NS.
# Usage : deploy_helm_chart_from_dir <dir> <ns> <release> [values_file...]
#         Values files are passed to helm in order; a later one wins.
# Example: deploy_helm_chart_from_dir ./chart infra infra-rls values.yaml overrides.yaml
#------------------------------------------------------------
deploy_helm_chart_from_dir() {
  if [ "$#" -lt 3 ]; then
    echo "Usage: deploy_helm_chart_from_dir <chart_dir> <namespace> <release_name> [values_file...]"
    return 1
  fi

  local chart_dir="$1"
  local namespace="$2"
  local release_name="$3"
  shift 3

  if [ ! -d "$chart_dir" ]; then
    log_error "Chart directory '$chart_dir' does not exist."
    return 1
  fi

  # Build helm command — upgrade --install is idempotent: works whether the
  # release exists or not, avoiding "already exists" failures on re-runs.
  local helm_cmd=(helm upgrade --install --wait --timeout "${startup_timeout}s" "$release_name" "$chart_dir" -n "$namespace")
  local values_file
  for values_file in "$@"; do
      [ -n "$values_file" ] && helm_cmd+=(-f "$values_file")
  done

  # Run helm and capture the exit code WITHOUT calling exit here.
  # deploy_infrastructure wraps this call with >/dev/null 2>&1 in non-debug
  # mode to suppress verbose output.  Any exit called inside that suppressed
  # block would terminate the whole script silently — returning lets the
  # caller's check_command_execution show a visible error instead.
  "${helm_cmd[@]}"
  local helm_exit=$?
  if [[ $helm_exit -ne 0 ]]; then
    return $helm_exit
  fi

  if is_app_running "$namespace"; then
    return 0
  else
    log_error "Helm chart deployment failed in namespace '$namespace'."
    return 1
  fi
}

#------------------------------------------------------------
# Description : Creates a K8s namespace if it doesn't exist.
#               Configures Docker Hub authentication if credentials available.
# Usage : create_namespace <namespace>
# Example: create_namespace mifosx-ns
#------------------------------------------------------------
create_namespace() {
  local namespace=$1

  # If namespace is in Terminating state, wait for natural deletion then force-clear
  # finalizers if it's stuck (common when operator was stopped before CR finalizers
  # were removed, or when a previous deploy was interrupted mid-teardown).
  if kubectl get namespace "$namespace" > /dev/null 2>&1; then
    local phase
    phase=$(kubectl get namespace "$namespace" -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
    if [[ "$phase" == "Terminating" ]]; then
      kubectl wait --for=delete namespace/"$namespace" --timeout=60s > /dev/null 2>&1 || true
      # If still stuck, force-remove namespace-level finalizers so Kubernetes can proceed
      if kubectl get namespace "$namespace" > /dev/null 2>&1; then
        kubectl patch namespace "$namespace" --type=merge \
          -p '{"spec":{"finalizers":null}}' > /dev/null 2>&1 || true
        kubectl wait --for=delete namespace/"$namespace" --timeout=60s > /dev/null 2>&1 || true
      fi
    fi
  fi

  # Create namespace if it still doesn't exist
  if ! kubectl get namespace "$namespace" > /dev/null 2>&1; then
    kubectl create namespace "$namespace" --dry-run=client -o yaml 2>/dev/null | kubectl apply -f - > /dev/null 2>&1
    check_command_execution $? "kubectl create namespace $namespace"
  fi

  # Configure Docker Hub authentication for this namespace
  # Script exits silently if DOCKERHUB_USERNAME/PASSWORD not set
  if [[ -f "$UTILS_DIR/k3s-docker-login.sh" ]]; then
    if [ "$debug" = true ]; then
      DOCKERHUB_USERNAME="${DOCKERHUB_USERNAME:-}" DOCKERHUB_PASSWORD="${DOCKERHUB_PASSWORD:-}" DOCKERHUB_EMAIL="${DOCKERHUB_EMAIL:-}" \
        "$UTILS_DIR/k3s-docker-login.sh" "$namespace"
    else
      DOCKERHUB_USERNAME="${DOCKERHUB_USERNAME:-}" DOCKERHUB_PASSWORD="${DOCKERHUB_PASSWORD:-}" DOCKERHUB_EMAIL="${DOCKERHUB_EMAIL:-}" \
        "$UTILS_DIR/k3s-docker-login.sh" "$namespace" > /dev/null 2>&1
    fi
  fi
}

#------------------------------------------------------------
# Description : Deploys infrastructure chart via Helm.
# Usage : deploy_infrastructure [redeploy_bool]
# Example: deploy_infrastructure true
#------------------------------------------------------------
deploy_infrastructure() {
  local redeploy="${1:-false}"

  if is_app_running "$INFRA_NAMESPACE" && [[ "$redeploy" == "false" ]]; then
    return 0
  fi

  log_section "Deploying infrastructure"

  if is_app_running "$INFRA_NAMESPACE"; then
    log_step "Removing existing infrastructure"
    delete_resources_in_namespace_matching_pattern "$INFRA_NAMESPACE"
    log_ok
  fi

  log_step "Creating namespace $INFRA_NAMESPACE"
  create_namespace "$INFRA_NAMESPACE"
  check_command_execution $? "create_namespace $INFRA_NAMESPACE"
  log_ok

  log_step "Console credentials (basic auth)"
  ensure_console_auth "$INFRA_NAMESPACE"
  check_command_execution $? "ensure_console_auth $INFRA_NAMESPACE"
  log_ok

  # The domain goes into a copy of the chart's values in the work dir, passed to helm as a
  # values file, so a deploy leaves the committed values.yaml unchanged.
  log_step "Updating FQDNs"
  mkdir -p "$DEPLOY_WORK_DIR"
  local infra_values="$DEPLOY_WORK_DIR/infra-values.yaml"
  cp "$INFRA_CHART_DIR/values.yaml" "$infra_values"
  apply_domain_to_file "$infra_values" "$GAZELLE_DOMAIN"
  log_ok

  ensure_helm_dependencies "$INFRA_CHART_DIR"

  # The raw Elasticsearch API's ingress is a debug ingress (GAZ-271): Kibana, Operate and the
  # importers reach Elasticsearch inside the cluster, so it is published only when
  # debug_ingresses is on. Elasticsearch itself is always deployed.
  local infra_overrides="$DEPLOY_WORK_DIR/infra-overrides.yaml"
  local es_ingress=false
  if debug_ingresses_on; then es_ingress=true; fi
  printf 'elasticsearch:\n  ingress:\n    enabled: %s\n' "$es_ingress" > "$infra_overrides"

  log_step "Helm chart (infra)"
  if [ "$debug" = true ]; then
    deploy_helm_chart_from_dir "$RUN_DIR/src/deployer/helm/infra" "$INFRA_NAMESPACE" "$INFRA_RELEASE_NAME" "$infra_values" "$infra_overrides"
  else
    deploy_helm_chart_from_dir "$RUN_DIR/src/deployer/helm/infra" "$INFRA_NAMESPACE" "$INFRA_RELEASE_NAME" "$infra_values" "$infra_overrides" >> /dev/null 2>&1
  fi
  check_command_execution $? "deploy_helm_chart_from_dir infra"
  log_ok

  log_banner "Infrastructure Deployed"
}

#------------------------------------------------------------
# Description : Applies K8s YAML manifests from a directory.
# Usage : apply_kube_manifests <directory> <namespace>
# Example: apply_kube_manifests ./k8s-files mifosx-ns
#------------------------------------------------------------
apply_kube_manifests() {
    if [ "$#" -ne 2 ]; then
        echo "Usage: apply_kube_manifests <directory> <namespace>"
        return 1
    fi
    
    local directory="$1"
    local namespace="$2"

    if [ ! -d "$directory" ]; then
        log_error "Directory '$directory' not found."
        return 1
    fi

    # Apply persistence-related manifests first
    for file in "$directory"/*persistence*.yaml; do
      if [ -f "$file" ]; then
        kubectl apply -f "$file" -n "$namespace" >> /dev/null 2>&1
        check_command_execution $? "kubectl apply -f $file -n $namespace"
      fi
  done

    # Apply other manifests
    for file in "$directory"/*.yaml; do
      if [[ "$file" != *persistence*.yaml && -f "$file" ]]; then
        kubectl apply -f "$file" -n "$namespace" >> /dev/null 2>&1
        check_command_execution $? "kubectl apply -f $file -n $namespace"
      fi
    done
}

#------------------------------------------------------------
# Description : Prints cleanup end message .
#------------------------------------------------------------
print_cleanup_end_message() {
  log_banner "Cleanup Complete"
  echo
}

#------------------------------------------------------------
# Description : Prints final deployment status and access info.
# Usage : print_deployment_end_message
# Example: print_deployment_end_message
#------------------------------------------------------------
print_deployment_end_message() {
  local data_gen_failed="${1:-false}"

  log_banner "Mifos Gazelle Ready"
  echo
  echo "  MifosX:        https://mifos.${GAZELLE_DOMAIN}"
  echo "  vNext Admin:   http://vnextadmin.${GAZELLE_DOMAIN}"
  echo "  Ops Web:       http://ops.${GAZELLE_DOMAIN}"
  echo "  Zeebe Operate: http://zeebe-operate.${GAZELLE_DOMAIN}"
  echo
  echo "  Consoles (Kibana, Elasticsearch, Redpanda console, mongo-express, Zeebe Operate, MinIO console)"
  echo "  ask for a login. User: $(kubectl get secret gazelle-console-auth -n "$INFRA_NAMESPACE" -o jsonpath='{.data.username}' 2>/dev/null | base64 -d)"
  echo "  Password: kubectl get secret gazelle-console-auth -n $INFRA_NAMESPACE -o jsonpath='{.data.password}' | base64 -d"
  echo
  echo "  kubectl get pods -A"
  echo
  if [[ "$data_gen_failed" == "true" ]]; then
    log_warn "Data generation did not complete — test payments and batch submissions will not work."
    log_warn "Once the cluster is stable, re-run:  $RUN_DIR/run.sh -m deploy -a setup-data -f \"$CONFIG_FILE_PATH\""
    echo
  fi
}

#------------------------------------------------------------
# Description : Deletes all or specific applications by namespace.
# Usage : delete_apps <ignored> <"app1 app2"|all>
# Example: delete_apps _ "mifosx vnext"
#------------------------------------------------------------
delete_apps() {
  local appsToDelete="$1"

  log_section "Removing applications"
  for app in $appsToDelete; do
    case "$app" in
      "vnext")
        log_step "Removing vNext"
        delete_resources_in_namespace_matching_pattern "$VNEXT_NAMESPACE"
        log_ok
        ;;
      "mifosx")
        log_step "Removing MifosX"
        delete_resources_in_namespace_matching_pattern "$MIFOSX_NAMESPACE"
        log_ok
        ;;
      "paymenthub")
        log_step "Removing Payment Hub EE"
        clean_phee
        log_ok
        ;;
      "infra")
        log_step "Removing infrastructure"
        delete_resources_in_namespace_matching_pattern "$INFRA_NAMESPACE"
        log_ok
        ;;
      "mastercard-demo")
        log_step "Removing Mastercard demo"
        cleanup
        log_ok
        ;;
      "openg2p")
        clean_openg2p
        ;;
      "openspp")
        log_step "Removing OpenSPP"
        cleanup_openspp
        log_ok
        ;;
      *)
        log_error "Invalid app '$app' for deletion. This should have been caught by validate_inputs."
        show_usage
        exit 1
        ;;
    esac
  done

  print_cleanup_end_message
}

#------------------------------------------------------------
# Description : With debug_ingresses on (GAZ-271), warns when /etc/hosts on this machine
#               lacks a debug ingress's host name: setup-env.sh writes those names only
#               when the switch is on, so turning it on needs one more setup-env.sh run.
# Usage : warn_missing_debug_hosts
#------------------------------------------------------------
warn_missing_debug_hosts() {
  debug_ingresses_on || return 0
  [[ "$environment" == "local" || "$environment" == "mac" ]] || return 0
  local component label missing=()
  for component in infra mifosx paymenthub vnext; do
    while IFS= read -r label; do
      [[ -n "$label" ]] || continue
      grep -qE "[[:space:]]$label\.$GAZELLE_DOMAIN([[:space:]]|\$)" /etc/hosts 2>/dev/null \
        || missing+=( "$label.$GAZELLE_DOMAIN" )
    done < <(comm -13 <(gazelle_component_hosts "$component" false | sort) \
                      <(gazelle_component_hosts "$component" true | sort))
  done
  if [[ ${#missing[@]} -gt 0 ]]; then
    log_warn "debug_ingresses is on, but /etc/hosts doesn't have: ${missing[*]}. Run: sudo ./setup-env.sh"
  fi
}

#------------------------------------------------------------
# Description : Orchestrates deployment of apps (infra, vnext, etc.).
# Usage : deploy_apps <"app1 app2"... > [redeploy]
# Example: deploy_apps _ "vnext mifosx" true
#------------------------------------------------------------
deploy_apps() {
  local appsToDeploy="$1"
  local redeploy="${2:-false}"
  local data_gen_failed=false

  log_with_verbose_check "$debug" "$DEBUG" "Apps to deploy: $appsToDeploy (redeploy=$redeploy)"

  # Ensure infra is up before any DPG deployment. The idempotency guard inside
  # deploy_infrastructure makes this a no-op if infra is already running.
  # Skip when infra itself is being deployed — its case arm handles that below.
  # Also skip for an OpenSPP-only deploy (brings its own PostGIS DB) and for
  # setup-data (HTTP data seeding + local CSV generation only).
  if [[ "$appsToDeploy" != *"infra"* && "$appsToDeploy" != "openspp" && "$appsToDeploy" != "setup-data" ]]; then
    deploy_infrastructure "false"
  fi

  for app in $appsToDeploy; do
    case "$app" in
      "infra")
        deploy_infrastructure "$redeploy"
        ;;
      "vnext")
        deploy_vnext
        ;;
      "mifosx")
        deploy_mifosx_from_yaml "$MIFOSX_MANIFESTS_DIR"
        if ! generate_mifosx_and_vnext_data; then
          data_gen_failed=true
        fi
        ;;
      "setup-data")
        if ! generate_mifosx_and_vnext_data; then
          data_gen_failed=true
        fi
        ;;
      "paymenthub")
        deploy_ph || return 1
        ;;
      "mastercard-demo")
        if [[ "$redeploy" == "true" ]]; then
          delete_apps "mastercard-demo"
        fi
        if ! kubectl get namespace "$PH_NAMESPACE" &> /dev/null; then
          log_error "Payment Hub namespace not found. Deploy paymenthub first: ./run.sh -a paymenthub"
          exit 1
        fi
        log_with_verbose_check "$debug" "$DEBUG" "MASTERCARD_CBS_HOME=$MASTERCARD_CBS_HOME"
        deploy_mastercard
        ;;
      "openg2p")
        deploy_openg2p || return 1
        ;;
      "openspp")
        # deploy_openspp handles redeploy itself, so its checks run before anything is removed.
        deploy_openspp || return 1
        ;;
      *)
        log_error "Unknown application '$app'. This should have been caught by validation."
        show_usage
        exit 1
        ;;
    esac
  done

  save_applied_domain
  warn_missing_debug_hosts
  print_deployment_end_message "$data_gen_failed"
}