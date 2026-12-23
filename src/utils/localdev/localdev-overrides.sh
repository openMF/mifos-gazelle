#!/usr/bin/env bash
# localdev-overrides.sh -- keep localdev components on their local builds across a redeploy (GAZ-385).
#
# localdev.py writes one file per component it switches to a local build into
# src/deployer/operators/paymenthub/config/cr/local/<name>.yaml (gitignored) and deletes it on --restore.
# A full deploy (paymenthub.sh) and apply-crs.sh source this file and merge those files over the committed
# manifests with `kubectl patch --local`, so the components come back on their hostPath builds instead of
# their images. Only on local clusters (k3s, Colima): a remote cluster can't see this machine's files.
#
# Each override file is a patch with three header lines:
#   # localdev-hostpath: <directory on this machine>
#   # localdev-app-type: springboot | webapp
#   # localdev-kind: cr | deployment     (deployment = the operator, which has no CR)
# A springboot component's jar isn't stored: the newest boot jar in <hostpath>/build/libs is used at
# deploy time, so a rebuild with a new jar name still works.
#
# localdev.py --debug (GAZ-66) writes <name>.debug next to these, with one header line:
#   # localdev-debug-options: -agentlib:jdwp=...
# Its JDK_JAVA_OPTIONS entry is appended to the CR's spec.environment, so the JVM listens for a debugger,
# whether the component runs its image or a local build. --debug-off deletes it.
#
# Opt out (deploy everything from its image): GAZELLE_LOCALDEV_OVERRIDES=false, or
# `localdev_overrides = false` under [kubernetes] in config/config.ini.
#
# Needs RUN_DIR. Messages go to stderr, so the manifests on stdout can be piped to kubectl.

LOCALDEV_OVERRIDE_DIR="${RUN_DIR}/src/deployer/operators/paymenthub/config/cr/local"

_localdev_off() {
  case "$(echo "${1:-}" | tr '[:upper:]' '[:lower:]')" in false|0|no|off) return 0 ;; esac
  return 1
}

# localdev_overrides_active <environment>: true when overrides apply on this deploy and there are any.
localdev_overrides_active() {
  local env="${1:-local}"
  [[ "$env" == "local" || "$env" == "mac" ]] || return 1
  _localdev_off "${GAZELLE_LOCALDEV_OVERRIDES:-}" && return 1
  if command -v crudini &>/dev/null && [[ -f "$RUN_DIR/config/config.ini" ]]; then
    _localdev_off "$(crudini --get "$RUN_DIR/config/config.ini" kubernetes localdev_overrides 2>/dev/null || true)" && return 1
  fi
  compgen -G "$LOCALDEV_OVERRIDE_DIR/*.yaml" > /dev/null || compgen -G "$LOCALDEV_OVERRIDE_DIR/*.debug" > /dev/null
}

# localdev_manifest_name <file>: metadata.name of the (single-document) manifest.
localdev_manifest_name() {
  awk '/^metadata:/ {m = 1; next} m && /^[^ #]/ {m = 0} m && /^  name:/ {print $2; exit}' "$1" || true
}

# localdev_boot_jar <hostpath>: the container path (/app/...) of the newest boot jar in build/libs, or nothing.
localdev_boot_jar() {
  local jar
  jar=$(ls -t "$1"/build/libs/*.jar 2>/dev/null | grep -v -- '-plain\.jar$' | head -1 || true)
  if [[ -n "$jar" ]]; then echo "/app/build/libs/$(basename "$jar")"; fi
}

# localdev_apply_override <manifest file>
# Prints the manifest with its component's overrides merged in: the local build (<name>.yaml), then the
# debugger agent (<name>.debug). Unchanged when it has none, or when one can't be used (a warning says
# why, and the component deploys without it).
localdev_apply_override() {
  local file="$1" name dbg out options patch res
  name=$(localdev_manifest_name "$file")
  dbg="$LOCALDEV_OVERRIDE_DIR/${name}.debug"
  if [[ -z "$name" || ! -f "$dbg" ]]; then _localdev_apply_build "$file"; return 0; fi

  out=$(_localdev_apply_build "$file")
  options=$(sed -n 's/^# localdev-debug-options: //p' "$dbg")
  patch="[{\"op\":\"add\",\"path\":\"/spec/environment/-\",\"value\":{\"name\":\"JDK_JAVA_OPTIONS\",\"value\":\"${options}\"}}]"
  if [[ "$options" != *jdwp* ]] || ! res=$(printf '%s\n' "$out" | kubectl patch --local -f - --type json -p "$patch" -o yaml 2>&1); then
    echo "  ⚠️  localdev: $name starts without the debugger: $dbg didn't apply${res:+ ($res)}" >&2
    printf '%s\n' "$out"; return 0
  fi
  printf '%s\n' "$res"
  echo "  🐞 localdev: $name listens for a debugger (port ${options##*:})" >&2
}

# _localdev_apply_build <manifest file>: the manifest with its local-build override (<name>.yaml) merged in.
_localdev_apply_build() {
  local file="$1" name ov
  name=$(localdev_manifest_name "$file")
  ov="$LOCALDEV_OVERRIDE_DIR/${name}.yaml"
  if [[ -z "$name" || ! -f "$ov" ]]; then cat "$file"; return 0; fi

  local hostpath app_type kind patch_type jar="" second="" out
  hostpath=$(sed -n 's/^# localdev-hostpath: //p' "$ov")
  app_type=$(sed -n 's/^# localdev-app-type: //p' "$ov")
  kind=$(sed -n 's/^# localdev-kind: //p' "$ov")
  patch_type=merge
  if [[ "$kind" == "deployment" ]]; then patch_type=strategic; fi

  if [[ ! -d "$hostpath" ]]; then
    echo "  ⚠️  localdev: $name stays on its image: $hostpath doesn't exist (saved in $ov)" >&2
    cat "$file"; return 0
  fi
  if [[ "$app_type" == "springboot" ]]; then
    jar=$(localdev_boot_jar "$hostpath")
    if [[ -z "$jar" ]]; then
      echo "  ⚠️  localdev: $name stays on its image: no boot jar in $hostpath/build/libs (build it, then redeploy or localdev.py --component)" >&2
      cat "$file"; return 0
    fi
    if [[ "$kind" == "deployment" ]]; then
      local container
      container=$(sed -n 's/^# localdev-container: //p' "$ov")
      second="{\"spec\":{\"template\":{\"spec\":{\"containers\":[{\"name\":\"${container}\",\"command\":[\"java\",\"-jar\",\"${jar}\"]}]}}}}"
    else
      second="{\"spec\":{\"localDev\":{\"jarPath\":\"${jar}\"}}}"
    fi
  fi

  if ! out=$(kubectl patch --local -f "$file" --type "$patch_type" -p "$(grep -v '^#' "$ov")" -o yaml 2>&1); then
    echo "  ⚠️  localdev: $name stays on its image: its override didn't apply ($out)" >&2
    cat "$file"; return 0
  fi
  if [[ -n "$second" ]] && ! out=$(printf '%s\n' "$out" | kubectl patch --local -f - --type "$patch_type" -p "$second" -o yaml 2>&1); then
    echo "  ⚠️  localdev: $name stays on its image: its jar path didn't apply ($out)" >&2
    cat "$file"; return 0
  fi
  printf '%s\n' "$out"
  echo "  🔧 localdev: $name runs from $hostpath${jar:+ ($jar)}" >&2
}
