#!/usr/bin/env bash
# Run with Bash 4+: bash tests/deployer/readiness.sh. No cluster is used.

RUN_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
BASE_DIR="$RUN_DIR"
# shellcheck source=src/deployer/deployer.sh
source "$RUN_DIR/src/deployer/deployer.sh" || exit 1

log_step() { :; }
log_section() { :; }
log_ok() { :; }
log_with_verbose_check() { :; }
log_warn() { warnings+="$*"$'\n'; }
log_banner() { events+="banner:$* "; }

assert_equal() {
    if [[ "$1" != "$2" ]]; then
        printf '  expected [%s], got [%s]\n' "$2" "$1"
        return 1
    fi
}

ready_pods='pod-a 1/1 Running 0 1m
pod-b 2/2 Running 0 1m'
poll_index=0
sleep() {
    sleep_seconds=$((sleep_seconds + $1))
    poll_index=$((poll_index + 1))
}
kubectl() {
    local response="${responses[poll_index]:-${responses[${#responses[@]}-1]}}"
    case "$response" in
        ready) printf '%s\n' "$ready_pods" ;;
        warning) echo 'kubectl warning' >&2; printf '%s\n' "$ready_pods" ;;
        empty) return 0 ;;
        error) echo 'API unavailable' >&2; return 1 ;;
        partial-error) printf '%s\n' "$ready_pods"; return 1 ;;
        *) printf '%s\n' "$response" ;;
    esac
}

test_wait() {
    local expected_status="$1" expected_sleeps="$2" timeout="$3"
    shift 3
    local responses=("$@") poll_index=0 sleep_seconds=0 status
    wait_for_pods_ready paymenthub "$timeout"
    status=$?
    assert_equal "$status" "$expected_status" &&
        assert_equal "$poll_index" "$expected_sleeps" &&
        assert_equal "$sleep_seconds" "$((expected_sleeps * 15))"
}

test_deployment() {
    local failure="$1" expected_events="$2" expected_status="$3"
    local events='' warnings='' status
    local PH_NAMESPACE=paymenthub VNEXT_NAMESPACE=vnext startup_timeout=60 redeploy=false

    kubectl() { return 0; }
    is_app_running() { return 1; }
    clean_phee() { :; }
    create_namespace() { :; }
    ensure_console_auth() { :; }
    manage_elastic_secrets() { :; }
    create_ingress_secret() { :; }
    create_ams_fineract_secret() { :; }
    deploy_source_bb_stand_in() { :; }
    deploy_ph_operator() { events+='operator '; }
    deploy_ph_infra_helm() { events+='infra '; [[ "$failure" != infra ]]; }
    wait_for_phee_crs_ready() { events+='cr '; [[ "$failure" != cr ]]; }
    wait_for_pods_ready() {
        events+='pods '
        assert_equal "$1:$2" paymenthub:60 || return 1
        [[ "$failure" != pods ]]
    }
    deploy_bpmns() { events+='bpmn '; }
    deploy_infrastructure() { :; }
    deploy_mifosx_from_yaml() { events+='mifosx '; }
    generate_mifosx_and_vnext_data() { :; }
    save_applied_domain() { events+='save '; }
    print_deployment_end_message() { events+='ready '; }

    deploy_apps 'paymenthub mifosx' false
    status=$?
    assert_equal "$status" "$expected_status" &&
        assert_equal "$events" "$expected_events"
}

test_dispatcher_failure() {
    local events='' status
    deploy_infrastructure() { :; }
    deploy_ph() { return 1; }
    deploy_mifosx_from_yaml() { events+='mifosx '; }
    generate_mifosx_and_vnext_data() { :; }
    save_applied_domain() { events+='save '; }
    print_deployment_end_message() { events+='ready '; }
    deploy_apps 'paymenthub mifosx' false
    status=$?
    assert_equal "$status" 1 && assert_equal "$events" ''
}

test_vnext_continues() {
    local events='' warnings='' status poll_index=0 responses=(empty)
    local VNEXT_NAMESPACE=vnext startup_timeout=60 redeploy=false
    local VNEXT_LAYER_DIRS=(crosscut apps reporting)
    is_app_running() { return 1; }
    delete_resources_in_namespace_matching_pattern() { :; }
    create_namespace() { :; }
    mkdir() { :; }
    cp() { :; }
    apply_domain_to_dir() { :; }
    vnext_restore_demo_data() { :; }
    apply_kube_manifests() { events+="$1 "; }
    vnext_wait_until_ready() { return 1; }
    deploy_vnext
    status=$?
    assert_equal "$status" 0 &&
        assert_equal "$events" 'crosscut apps reporting banner:vNext Deployed ' &&
        [[ "$warnings" == *'continuing with next layer'* ]] &&
        [[ "$warnings" == *"vNext isn't serving participants yet"* ]]
}

failures=0
run_test() {
    local name="$1"
    shift
    if ( "$@" ); then
        printf 'PASS %s\n' "$name"
    else
        printf 'FAIL %s\n' "$name"
        failures=$((failures + 1))
    fi
}

run_test 'healthy pods need three samples' test_wait 0 2 60 ready
run_test 'kubectl warnings do not affect ready pods' test_wait 0 2 60 warning
run_test 'failed queries time out' test_wait 1 4 60 error
run_test 'failed queries with stdout time out' test_wait 1 4 60 partial-error
run_test 'empty responses time out' test_wait 1 4 60 empty
run_test 'query failure resets stability' test_wait 0 5 120 ready ready error ready
run_test 'empty response resets stability' test_wait 0 5 120 ready ready empty ready
run_test 'unready response resets stability' test_wait 0 5 120 ready ready 'pod 0/1 Running 0 1m' ready
run_test 'partially ready containers time out' test_wait 1 4 60 'pod 1/2 Running 0 1m'
run_test 'pending pods time out' test_wait 1 4 60 'pod 0/1 Pending 0 1m'
run_test 'crashing pods time out' test_wait 1 4 60 'pod 0/1 CrashLoopBackOff 3 1m'
run_test 'image pull failures time out' test_wait 1 4 60 'pod 0/1 ImagePullBackOff 0 1m'
run_test 'infra failure stops deployment' test_deployment infra 'infra ' 1
run_test 'CR failure stops deployment' test_deployment cr 'infra operator cr ' 1
run_test 'pod failure stops deployment' test_deployment pods 'infra operator cr pods ' 1
run_test 'healthy deployment continues' test_deployment none 'infra operator cr pods bpmn banner:Payment Hub EE Deployed mifosx save ready ' 0
run_test 'dispatcher propagates Payment Hub failure' test_dispatcher_failure
run_test 'vNext keeps warning and continuing' test_vnext_continues

printf '%s failing test(s)\n' "$failures"
[[ "$failures" -eq 0 ]]
