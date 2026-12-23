#!/usr/bin/env bash

source "$RUN_DIR/src/utils/logger.sh" || { echo "FATAL: Could not source logger.sh. Check RUN_DIR: $RUN_DIR"; exit 1; }
source "$RUN_DIR/src/utils/helpers.sh" || { echo "FATAL: Could not source helpers.sh. Check RUN_DIR: $RUN_DIR"; exit 1; }
source "$RUN_DIR/src/utils/gazelle-hosts.sh" || { echo "FATAL: Could not source gazelle-hosts.sh. Check RUN_DIR: $RUN_DIR"; exit 1; }
source "$RUN_DIR/src/environmentSetup/environmentSetup.sh" || { echo "FATAL: Could not source environmentSetup.sh. Check RUN_DIR: $RUN_DIR"; exit 1; }
source "$RUN_DIR/src/deployer/deployer.sh" || { echo "FATAL: Could not source deployer.sh. Check RUN_DIR: $RUN_DIR"; exit 1; }

DEFAULT_CONFIG_FILE="$RUN_DIR/config/config.ini"

#------------------------------------------------------------------------------
# function: resolve_invoker_user
# Description: Resolves the username of the user who invoked the script.
#              In setup-env.sh (sudo context) checks SUDO_USER first.
#              In run.sh (no sudo) whoami is always correct.
#------------------------------------------------------------------------------
resolve_invoker_user() {
  if [[ -n "${SUDO_USER:-}" && "${SUDO_USER}" != "root" ]]; then
    printf '%s\n' "$SUDO_USER"
    return
  fi
  whoami
}

#------------------------------------------------------------------------------
# Function : install_crudini
# Description: Installs the 'crudini' tool if it is not already installed.
#------------------------------------------------------------------------------
install_crudini() {
    if ! command -v crudini &> /dev/null; then
        log_with_level "$INFO" "crudini not found. Attempting to install..."
        if [[ "$(uname -s)" == "Darwin" ]]; then
            # crudini is a Python CLI tool (not a Homebrew formula).
            # Modern macOS with Homebrew-managed Python blocks plain pip install;
            # use pipx which handles the venv isolation automatically.
            local user_home
            user_home=$(eval echo "~${SUDO_USER:-$k8s_user}")
            # Ensure ~/.local/bin is on PATH (pipx installs there)
            export PATH="$user_home/.local/bin:$PATH"
            if ! command -v pipx &>/dev/null; then
                run_brew install pipx >/dev/null 2>&1
            fi
            local pipx_bin=""
            for candidate in /opt/homebrew/bin/pipx /usr/local/bin/pipx "$user_home/.local/bin/pipx"; do
                if [[ -x "$candidate" ]]; then pipx_bin="$candidate"; break; fi
            done
            if [[ -z "$pipx_bin" ]]; then
                log_with_level "$ERROR" "pipx not found after install. Please install crudini manually: brew install pipx && pipx install crudini"
                exit 1
            fi
            sudo -u "${SUDO_USER:-$k8s_user}" "$pipx_bin" install crudini >/dev/null 2>&1
        elif command -v apt-get &> /dev/null; then
            sudo apt-get update && sudo apt-get install -y crudini
        elif command -v dnf &> /dev/null; then
            sudo dnf install -y crudini
        elif command -v yum &> /dev/null; then
            sudo yum install -y crudini
        else
            log_with_level "$ERROR" "No supported package manager found (brew/apt-get/dnf/yum). Please install crudini manually."
            exit 1
        fi
        if ! command -v crudini &> /dev/null; then
            log_with_level "$ERROR" "Failed to install crudini. Exiting."
            exit 1
        fi
        log_with_level "$INFO" "crudini installed successfully."
    fi
}

#------------------------------------------------------------------------------
# Function : setup_logging
# Description: If logging=true in config.ini, tees all subsequent stdout+stderr
#              to /tmp/gazelle-YYYYMMDD-HHMM.log. Uses grep rather than crudini
#              because crudini may not be installed yet when this is called.
#              Must be called before welcome() to capture the full run.
# Parameters:
#   $1 - Path to config.ini
#------------------------------------------------------------------------------
setup_logging() {
    local config="$1"
    local log_enabled
    log_enabled=$(grep -E '^\s*logging\s*=' "$config" 2>/dev/null | tail -1 \
        | awk -F'=' '{print $2}' | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')
    if [[ "$log_enabled" == "true" ]]; then
        GAZELLE_LOG="/tmp/gazelle-$(date +%Y%m%d-%H%M).log"
        export GAZELLE_LOG
        exec > >(tee -a "$GAZELLE_LOG") 2>&1
        echo "  Log: $GAZELLE_LOG"
        echo
    fi
}

#------------------------------------------------------------------------------
# Function : load_config_from_file
# Description: Loads configuration parameters from the specified INI file using 'crudini'.
# Parameters:
#   $1 - Path to the configuration INI file.
#------------------------------------------------------------------------------
load_config_from_file() {
    local config_path="$1"
    log_with_level "$INFO" "Attempting to load configuration from $config_path using crudini."

    if [ ! -f "$config_path" ]; then
        log_with_level "$WARNING" "Configuration file not found: $config_path. Proceeding with defaults and command-line arguments."
        return 0
    fi

    # Read [general] section
    local config_mode=$(crudini --get "$config_path" general mode 2>/dev/null)
    if [[ -n "$config_mode" ]]; then mode="$config_mode"; fi
    local config_gazelle_domain=$(crudini --get "$config_path" general GAZELLE_DOMAIN 2>/dev/null)
    if [[ -n "$config_gazelle_domain" ]]; then GAZELLE_DOMAIN="$config_gazelle_domain"; fi
    local config_gazelle_version=$(crudini --get "$config_path" general GAZELLE_VERSION 2>/dev/null)
    if [[ -n "$config_gazelle_version" ]]; then GAZELLE_VERSION="$config_gazelle_version"; fi
    local config_startup_timeout=$(crudini --get "$config_path" general startup_timeout 2>/dev/null)
    if [[ -n "$config_startup_timeout" ]]; then startup_timeout="$config_startup_timeout"; fi
    # Login for the console ingresses (GAZ-387); a password is generated when none is set
    console_username=$(crudini --get "$config_path" general console_username 2>/dev/null)
    console_password=$(crudini --get "$config_path" general console_password 2>/dev/null)

    # Read [kubernetes] section
    local config_environment=$(crudini --get "$config_path" kubernetes environment 2>/dev/null)
    if [[ -n "$config_environment" ]]; then environment="$config_environment"; fi
    local config_k8s_version=$(crudini --get "$config_path" kubernetes k8s_version 2>/dev/null)
    if [[ -n "$config_k8s_version" ]]; then k8s_version="$config_k8s_version"; fi
    local config_k8s_user=$(crudini --get "$config_path" kubernetes k8s_user 2>/dev/null)
    if [[ -n "$config_k8s_user" ]]; then
        if [[ "$config_k8s_user" == "\$USER" || "$config_k8s_user" == '$USER' ]]; then
            k8s_user="$(resolve_invoker_user)"
            #log_with_level "$INFO" "Expanded '\$USER' in config to invoking username: $k8s_user"
        else
            k8s_user="$config_k8s_user"
        fi
    fi
    local config_kubeconfig_path=$(crudini --get "$config_path" kubernetes kubeconfig_path 2>/dev/null)
    if [[ -n "$config_kubeconfig_path" ]]; then
        if [[ "$config_kubeconfig_path" == "~/.kube/config" ]]; then
            k8s_user_home=$(eval echo "~$k8s_user")
            kubeconfig_path="$k8s_user_home/.kube/config"
            #log_with_level "$INFO" "Expanded kubeconfig_path to: $kubeconfig_path"
        else
            kubeconfig_path="$config_kubeconfig_path"
        fi
    fi
    local config_helm_version=$(crudini --get "$config_path" kubernetes helm_version 2>/dev/null)
    if [[ -n "$config_helm_version" ]]; then helm_version="$config_helm_version"; fi
    # local config_k8s_current_release_list=$(crudini --get "$config_path" kubernetes k8s_current_release_list 2>/dev/null)
    # if [[ -n "$config_k8s_current_release_list" ]]; then k8s_current_release_list="$config_k8s_current_release_list"; fi
    local config_k8s_cpu=$(crudini --get "$config_path" kubernetes k8s_cpu 2>/dev/null)
    if [[ -n "$config_k8s_cpu" ]]; then k8s_cpu="$config_k8s_cpu"; fi
    local config_k8s_mem=$(crudini --get "$config_path" kubernetes k8s_mem 2>/dev/null)
    if [[ -n "$config_k8s_mem" ]]; then k8s_mem="$config_k8s_mem"; fi
    local config_min_free_space=$(crudini --get "$config_path" kubernetes min_free_space 2>/dev/null)
    if [[ -n "$config_min_free_space" ]]; then min_free_space="$config_min_free_space"; fi
    local config_linux_os_list=$(crudini --get "$config_path" kubernetes linux_os_list 2>/dev/null)
    if [[ -n "$config_linux_os_list" ]]; then linux_os_list="$config_linux_os_list"; fi
    local config_ubuntu_ok_versions_list=$(crudini --get "$config_path" kubernetes ubuntu_ok_versions_list 2>/dev/null)
    if [[ -n "$config_ubuntu_ok_versions_list" ]]; then ubuntu_ok_versions_list="$config_ubuntu_ok_versions_list"; fi

    local config_node_host=$(crudini --get "$config_path" multinode NODE_HOST 2>/dev/null)
    if [[ -n "$config_node_host" ]]; then join_node_host="$config_node_host"; fi
    local config_node_ssh_user=$(crudini --get "$config_path" multinode NODE_SSH_USER 2>/dev/null)
    if [[ -n "$config_node_ssh_user" ]]; then
        if [[ "$config_node_ssh_user" == '$USER' ]]; then
            join_ssh_user="$(resolve_invoker_user)"
        else
            join_ssh_user="$config_node_ssh_user"
        fi
    fi
    local config_node_identity_file=$(crudini --get "$config_path" multinode NODE_IDENTITY_FILE 2>/dev/null)
    if [[ -n "$config_node_identity_file" ]]; then join_identity_file="$config_node_identity_file"; fi
    local config_node_role=$(crudini --get "$config_path" multinode NODE_ROLE 2>/dev/null)
    if [[ -n "$config_node_role" ]]; then join_role="$config_node_role"; fi

    # Read app enablement flags and construct the 'apps' variable
    local enabled_apps_list=""
    local valid_apps=("infra" "vnext" "paymenthub" "mifosx" "mastercard-demo" "openg2p" "openspp")

    for app_name in "${valid_apps[@]}"; do
        local app_enabled=$(crudini --get "$config_path" "$app_name" enabled 2>/dev/null)
        app_enabled=$(echo "$app_enabled" | tr '[:upper:]' '[:lower:]')
        if [[ "$app_enabled" == "true" ]]; then
            enabled_apps_list+=" $app_name"
            #log_with_level "$INFO" "Config indicates '$app_name' is enabled."
        fi
    done
    apps=$(echo "$enabled_apps_list" | xargs)

    # Dynamically load all variables from config.ini sections
    # Get all sections from config file
    local all_sections=$(crudini --get "$config_path" 2>/dev/null)

    for section in $all_sections; do
        # Get all keys in this section
        local section_keys=$(crudini --get "$config_path" "$section" 2>/dev/null || true)

        # Export each key-value pair
        while IFS= read -r var_name; do
            if [[ -n "$var_name" ]]; then
                # Check if variable is already set to a non-empty value (preserves special handling like k8s_user)
                current_value="${!var_name:-}"
                if [[ -z "$current_value" ]]; then
                    value=$(crudini --get "$config_path" "$section" "$var_name" 2>/dev/null)
                    if [[ -n "$value" ]]; then
                        # Store value as-is, let bash expand variables when referenced
                        eval "export $var_name=\"\$value\""
                        #log_with_level "$INFO" "Loaded from config [$section]: $var_name=$value"
                    fi
                #else
                    #log_with_level "$INFO" "Skipped (already set) [$section]: $var_name=$current_value"
                fi
            fi
        done <<< "$section_keys"
    done
}

#------------------------------------------------------------------------------
# Function : welcome
# Description: Displays a welcome message for Mifos Gazelle.
#------------------------------------------------------------------------------
welcome() {
    echo -e "${BLUE}"
    echo -e " ██████   █████  ███████ ███████ ██      ██      ███████ "
    echo -e "██       ██   ██    ███  ██      ██      ██      ██      "
    echo -e "██   ███ ███████   ███   █████   ██      ██      █████   "
    echo -e "██    ██ ██   ██  ███    ██      ██      ██      ██      "
    echo -e " ██████  ██   ██ ███████ ███████ ███████ ███████ ███████ "
    echo -e "${RESET}"
    echo -e "Mifos Gazelle — Digital Public Infrastructure as a Solution (DaaS) deployment tool."
    echo -e "Deploys MifosX, Payment Hub EE and Mojaloop vNext on Kubernetes."
    echo
}

#------------------------------------------------------------------------------
# Function : show_usage
# Description: Displays usage information for the script.
#------------------------------------------------------------------------------
show_usage() {
    echo "
    USAGE: $0 [-f <config_file_path>] -m [mode] -a [apps] -e [environment] -d [true/false] -r [true/false]

    Deploys or removes Mifos Gazelle applications on an already-configured cluster.
    Run 'sudo ./setup-env.sh' first to set up the environment (k3s, /etc/hosts, tools).

    Example 1 : $0 -m deploy                                  # deploy all apps enabled in config.ini
    Example 2 : $0 -m deploy -a paymenthub                    # deploy PaymentHub only
    Example 3 : $0 -m deploy -a \"mifosx,vnext\"                # deploy MifosX and vNext only
    Example 4 : $0 -m deploy -e remote -d true                # deploy on remote cluster with debug
    Example 5 : $0 -m cleanapps                               # delete all deployed apps
    Example 6 : $0 -m cleanapps -a paymenthub                 # delete PaymentHub only
    Example 7 : $0 -f /opt/my_config.ini -m deploy            # use a custom config file
    Example 8 : $0 -m deploy -a setup-data                    # re-run data generation

    Options:
    -f config_file_path .. Specify an alternative config.ini file path (optional)
    -m mode .............. deploy|cleanapps (required)
    -u user .............. non-root user for k8s operations (optional, defaults to \$USER)
    -a apps .............. Comma-separated list of apps or 'all' (optional)
                           Valid: vnext paymenthub mifosx infra mastercard-demo openg2p openspp setup-data all
    -e environment ....... local (default) | remote
    -d debug ............. true|false (optional, default=false)
    -r redeploy .......... true|false (optional, default=true)
    -h|H ................. display this message

    For environment setup and teardown use sudo ./setup-env.sh (see --help).
    "
}

#------------------------------------------------------------------------------
# Function : auto_detect_environment
# Description: Promotes 'local' to 'mac' on macOS so the Colima code path is
#              used automatically without any config change.
#------------------------------------------------------------------------------
auto_detect_environment() {
    if [[ "${environment:-local}" == "local" && "$(uname -s)" == "Darwin" ]]; then
        environment="mac"
        log_with_level "$INFO" "Detected OS: macOS — using Colima/Homebrew path"
    elif [[ "${environment:-local}" == "local" ]]; then
        log_with_level "$INFO" "Detected OS: $(uname -s) — using local k3s path"
    fi
}

#------------------------------------------------------------------------------
# Function : check_duplicates
# Description: Checks for duplicate entries in an array.
# Parameters:
#   $1 - Name of the array variable to check (passed by name).
#------------------------------------------------------------------------------
check_duplicates() {
    local -n arr=$1
    local -A seen
    
    for app in "${arr[@]}"; do
        if [[ ${seen[$app]} ]]; then
            #echo "Error: Duplicate entry found: '$app'"
            return 1
        fi
        seen[$app]=1
    done
    return 0
}

#------------------------------------------------------------------------------
# Function : validate_inputs
# Description: Validates command-line inputs and configuration parameters.
#------------------------------------------------------------------------------
validate_inputs() {
    if [[ -z "$mode" || -z "$k8s_user" ]]; then
        log_error "Required options -m (mode) and -u (user) must be provided."
        show_usage
        exit 1
    fi

    if [[ "$k8s_user" == "root" ]]; then
        log_error "The specified user cannot be root. Please specify a non-root user."
        show_usage
        exit 1
    fi

    if [[ "$mode" != "deploy" && "$mode" != "cleanapps" ]]; then
        log_error "Invalid mode '$mode'. run.sh accepts: deploy | cleanapps"
        log_error "For environment setup and teardown use: sudo ./setup-env.sh [-m cleanall]"
        show_usage
        exit 1
    fi

    if [[ "$mode" == "deploy" || "$mode" == "cleanapps" ]]; then
        if [[ -z "$apps" ]]; then
            log_warn "No apps specified via -a or config file. Defaulting to 'all'."
            apps="all"
        fi
        local ALL_VALID_APPS="infra vnext paymenthub mifosx mastercard-demo openg2p openspp setup-data all"
        local CORE_APPS="infra vnext paymenthub mifosx"

        local current_apps_array
        IFS=' ' read -r -a current_apps_array <<< "$apps"
        log_with_verbose_check "$debug" "$DEBUG" "Apps array: ${current_apps_array[*]}"

        local found_all_keyword="false"
        local specific_apps_count=0

        for app_item in "${current_apps_array[@]}"; do
            if ! [[ " $ALL_VALID_APPS " =~ " $app_item " ]]; then
                log_error "Invalid app '$app_item'. Must be one of: ${ALL_VALID_APPS// /, }."
                show_usage
                exit 1
            fi
            if [[ "$app_item" == "all" ]]; then
                found_all_keyword="true"
            else
                ((specific_apps_count++))
            fi
        done

        # Check for duplicate apps
        if ! check_duplicates current_apps_array; then
            log_error "Duplicate applications specified in -a flag."
            show_usage
            exit 1
        fi

        if [[ "$found_all_keyword" == "true" ]]; then
            if [[ "$specific_apps_count" -gt 0 ]]; then
                log_error "Cannot combine 'all' with specific apps. Use either 'all' or a list, not both."
                show_usage
                exit 1
            fi
            apps="$CORE_APPS"
            log_with_verbose_check "$debug" "$DEBUG" "Expanded 'all' to: $apps"
        fi

        log_with_verbose_check "$debug" "$DEBUG" "Apps to process: $apps"
        if [[ " $apps " =~ " infra " ]]; then
            if [[ "$mode" == "deploy" ]]; then
                # for mode = deploy ensure 'infra' is first app if present
                apps="infra $(echo "$apps" | sed 's/infra//')"
                apps=$(echo "$apps" | xargs)
            else # mode = cleanapps
                # for mode = cleanapps ensure 'infra' is last app if present
                apps="$(echo "$apps" | sed 's/infra//') infra"
                apps=$(echo "$apps" | xargs)
            fi
        fi
        log_with_verbose_check "$debug" "$DEBUG" "Final app order: $apps"
    fi

    if [[ -n "$debug" && "$debug" != "true" && "$debug" != "false" ]]; then
        log_error "Invalid value for debug. Use 'true' or 'false'."
        show_usage
        exit 1
    fi

    if [[ -n "$redeploy" && "$redeploy" != "true" && "$redeploy" != "false" ]]; then
        log_error "Invalid value for redeploy. Use 'true' or 'false'."
        show_usage
        exit 1
    fi

    if [[ -n "$environment" && "$environment" != "local" && "$environment" != "remote" && "$environment" != "mac" ]]; then
        log_error "Invalid environment '$environment'. Must be 'local' or 'remote'."
        show_usage
        exit 1
    fi

    if [[ "$environment" == "local" ]]; then
        if [[ -z "$k8s_version" ]]; then
            log_error "k8s_version must be specified for local environment."
            show_usage
            exit 1
        fi
    fi

    if [[ "$environment" == "remote" && -n "$kubeconfig_path" ]]; then
        if [[ ! -f "$kubeconfig_path" ]]; then
            log_error "kubeconfig_path '$kubeconfig_path' does not exist or is not a file."
            show_usage
            exit 1
        fi
    fi

    if [[ "$(uname -s)" != "Darwin" ]]; then
        if [[ ! " $linux_os_list " =~ " Ubuntu " ]]; then
            log_error "Only Ubuntu is supported in linux_os_list: $linux_os_list."
            show_usage
            exit 1
        fi

        local os_version
        os_version=$(lsb_release -r -s | cut -d'.' -f1)
        if [[ ! " $ubuntu_ok_versions_list " =~ " $os_version " ]]; then
            log_error "Ubuntu version '$os_version' is not supported. Supported versions: $ubuntu_ok_versions_list."
            show_usage
            exit 1
        fi
    fi

    environment="${environment:-local}"
    debug="${debug:-false}"
    redeploy="${redeploy:-true}"

    local resolved_user="${k8s_user:-$(resolve_invoker_user)}"
    k8s_user_home=$(eval echo "~$resolved_user")
    if [[ -z "$k8s_user_home" || ! -d "$k8s_user_home" ]]; then
        log_error "Home directory for user '$resolved_user' does not exist ('$k8s_user_home')."
        exit 1
    fi

    if [[ ( "$environment" == "remote" || "$environment" == "mac" ) && -z "$kubeconfig_path" ]]; then
        kubeconfig_path="$k8s_user_home/.kube/config"
        log_with_level "$INFO" "No kubeconfig_path specified in config.ini for $environment environment. Defaulting to $kubeconfig_path"
    fi
} #validate_inputs

#------------------------------------------------------------------------------
# Function : get_options
# Description: Parses command-line options and populates a map with the values.
# Parameters:
#   $1 - Name of the associative array to populate with options.
#   Remaining parameters - Command-line arguments to parse.
#------------------------------------------------------------------------------
get_options() {
    local -n options_map=$1
    shift

    OPTIND=1
    while getopts "m:k:d:a:v:u:r:f:e:hH" OPTION ; do
        case "${OPTION}" in
            f) options_map["config_file_path"]="${OPTARG}" ;;
            m) options_map["mode"]="${OPTARG}" ;;
            d) options_map["debug"]="${OPTARG}" ;;
            a) options_map["apps"]="${OPTARG}" ;;
            u) options_map["k8s_user"]="${OPTARG}" ;;
            r) options_map["redeploy"]="${OPTARG}" ;;
            e) options_map["environment"]="${OPTARG}" ;;
            h|H) show_usage;
                 exit 0 ;;
            *) echo "Unknown option: -${OPTION}"
               show_usage;
               exit 1 ;;
        esac
    done
}

#------------------------------------------------------------------------------
# Function : clean_up
# Description: Performs graceful cleanup on script exit.
#------------------------------------------------------------------------------
clean_up() {
    echo
    log_warn "Caught interrupt — performing graceful cleanup."
    exit 2
}

#------------------------------------------------------------------------------
# Function : trap_ctrlc
# Description: Handles Ctrl-C (SIGINT) signal to perform cleanup.
#------------------------------------------------------------------------------
trap_ctrlc() {
    echo
    clean_up
}

trap "trap_ctrlc" 2


# Global variables that will hold the final configuration
mode=""
#k8s_user=""
apps=""
environment=""
debug="false"
redeploy="true"
kubeconfig_path=""
#helm_version=""
# min_free_space=30
# linux_os_list="Ubuntu"
#ubuntu_ok_versions_list=""
CONFIG_FILE_PATH="$DEFAULT_CONFIG_FILE"

main() {
    # Determine config file path early (before full option parsing) so that
    # logging can be set up before welcome() prints anything.
    local early_config="$DEFAULT_CONFIG_FILE"
    local args=("$@")
    for ((i=0; i<${#args[@]}; i++)); do
        if [[ "${args[i]}" == "-f" && $((i+1)) -lt ${#args[@]} ]]; then
            early_config="${args[$((i+1))]}"
            break
        fi
    done
    setup_logging "$early_config"

    welcome
    install_crudini
    if [[ $# -gt 0 && ! "$1" =~ ^- ]]; then
        echo "ERROR: Invalid command syntax. All options must start with a hyphen (e.g., -m)."
        show_usage
        exit 1
    fi

    local -A cmd_args_map
    get_options cmd_args_map "$@"

    for key in "${!cmd_args_map[@]}"; do
        if [[ "${cmd_args_map[$key]}" =~ ^- ]]; then
            echo "ERROR: Argument for flag '-${key:0:1}' cannot start with a hyphen (found '${cmd_args_map[$key]}')."
            echo "It looks like you missed a value or provided flags out of order."
            show_usage
            exit 1
        fi
    done
    shift $((OPTIND - 1))
    if [[ $# -gt 0 ]]; then
        echo "ERROR: Unexpected or malformed argument(s) detected: $@"
        echo "Every option must have a flag (e.g., use -m instead of just m)."
        show_usage
        exit 1
    fi

    if [[ -n "${cmd_args_map["config_file_path"]}" ]]; then
        CONFIG_FILE_PATH="${cmd_args_map["config_file_path"]}"
    fi
    log_with_level "$INFO" "Using config file: $CONFIG_FILE_PATH"

    load_config_from_file "$CONFIG_FILE_PATH"


    if [[ -n "${cmd_args_map["mode"]}" ]]; then mode="${cmd_args_map["mode"]}"; fi
    if [[ -n "${cmd_args_map["k8s_user"]}" ]]; then k8s_user="${cmd_args_map["k8s_user"]}"; fi
    if [[ -n "${cmd_args_map["apps"]}" ]]; then
        apps=$(echo "${cmd_args_map["apps"]}" | tr ',' ' ')
        log_with_level "$INFO" "CLI apps converted to space-separated: $apps"
    fi
    if [[ -n "${cmd_args_map["debug"]}" ]]; then debug="${cmd_args_map["debug"]}"; fi
    if [[ -n "${cmd_args_map["redeploy"]}" ]]; then redeploy="${cmd_args_map["redeploy"]}"; fi
    if [[ -n "${cmd_args_map["environment"]}" ]]; then environment="${cmd_args_map["environment"]}"; fi

    auto_detect_environment
    validate_inputs

    # Set KUBECONFIG now that kubeconfig_path is fully resolved (config + defaults applied)
    export KUBECONFIG="$kubeconfig_path"

    if [ "$mode" == "deploy" ]; then
        echo -e "${YELLOW}WARN${RESET}   This deployment is recommended for demo, test and educational purposes only."
        echo
        deploy_apps "$apps" "$redeploy" || exit 1
    elif [ "$mode" == "cleanapps" ]; then
        log_with_verbose_check "$debug" "$INFO" "Cleaning up Mifos Gazelle applications only"
        delete_apps "$apps"
    else
        show_usage
        exit 1
    fi
}