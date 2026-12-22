#!/usr/bin/env bash
# gazelle-hosts.sh — the ingress host names each Gazelle component publishes (GAZ-271).
#
# One list, used in two places so they can't drift apart:
#   - add_hosts (src/environmentSetup/environmentSetup.sh) writes these names into /etc/hosts;
#   - src/utils/test-scripts/verify-endpoints.sh checks that the ingresses on the cluster
#     are exactly these names, no more and no fewer.
# A change that adds or removes an ingress must change this file too.
#
# Each name is the first label of the host: "ops" is ops.<GAZELLE_DOMAIN>.
#
# The *_DEBUG_HOSTS lists are ingresses that are off by default, because nothing outside
# the cluster needs them: turn them on with `debug_ingresses = true` under [kubernetes] in
# config/config.ini (or GAZELLE_DEBUG_INGRESSES=true), then run `sudo ./setup-env.sh` so
# that /etc/hosts gets their names, and redeploy.

GAZELLE_INFRA_HOSTS=( keycloak-ops kibana mongoexpress redpanda-console )
# the raw Elasticsearch API; Kibana, Operate and the importers reach Elasticsearch inside the cluster
GAZELLE_INFRA_DEBUG_HOSTS=( elasticsearch )

# workflow: the OpenSPP agri-credit demo's workflow route calls the engine at workflow.<domain>
GAZELLE_MIFOSX_HOSTS=( mifos workflow )
# the other MifosX module APIs; the src/utils/demo-*.sh scripts use port-forwards instead
GAZELLE_MIFOSX_DEBUG_HOSTS=( credit-bureau loan-module message-gateway )

GAZELLE_PAYMENTHUB_HOSTS=( ops ops-bk bulk-processor channel minio-console zeebe-operate )
GAZELLE_PAYMENTHUB_DEBUG_HOSTS=( )

GAZELLE_VNEXT_HOSTS=( vnextadmin fspiop )
GAZELLE_VNEXT_DEBUG_HOSTS=( )

# Optional components, off by default. Their names are written to /etc/hosts as before;
# verify-endpoints.sh does not check them.
GAZELLE_OPENSPP_HOSTS=( openspp )
GAZELLE_OPENG2P_HOSTS=( openg2p social-registry pbms spar g2p-bridge keycloak )

# debug_ingresses_on: true when the debug ingresses are turned on. The environment
# variable GAZELLE_DEBUG_INGRESSES wins over debug_ingresses in config.ini.
debug_ingresses_on() {
  local v="${GAZELLE_DEBUG_INGRESSES:-${debug_ingresses:-false}}"
  [[ "$(printf %s "$v" | tr "[:upper:]" "[:lower:]")" == "true" ]]
}

# gazelle_component_hosts <component> [with_debug: true|false]
# Prints the component's host labels, one per line (infra, mifosx, paymenthub, vnext,
# openspp, openg2p). With_debug defaults to debug_ingresses_on.
gazelle_component_hosts() {
  local component="$1" with_debug="${2:-}"
  if [[ -z "$with_debug" ]]; then
    if debug_ingresses_on; then with_debug=true; else with_debug=false; fi
  fi
  local base debug
  case "$component" in
    infra)      base="GAZELLE_INFRA_HOSTS[@]";      debug="GAZELLE_INFRA_DEBUG_HOSTS[@]" ;;
    mifosx)     base="GAZELLE_MIFOSX_HOSTS[@]";     debug="GAZELLE_MIFOSX_DEBUG_HOSTS[@]" ;;
    paymenthub) base="GAZELLE_PAYMENTHUB_HOSTS[@]"; debug="GAZELLE_PAYMENTHUB_DEBUG_HOSTS[@]" ;;
    vnext)      base="GAZELLE_VNEXT_HOSTS[@]";      debug="GAZELLE_VNEXT_DEBUG_HOSTS[@]" ;;
    openspp)    base="GAZELLE_OPENSPP_HOSTS[@]";    debug="" ;;
    openg2p)    base="GAZELLE_OPENG2P_HOSTS[@]";    debug="" ;;
    *) echo "gazelle_component_hosts: unknown component '$component'" >&2; return 1 ;;
  esac
  local h
  for h in "${!base}"; do echo "$h"; done
  if [[ "$with_debug" == "true" && -n "$debug" ]]; then
    for h in "${!debug}"; do echo "$h"; done
  fi
}
