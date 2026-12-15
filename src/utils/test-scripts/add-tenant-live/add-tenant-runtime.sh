#!/usr/bin/env bash
# =============================================================================
# add-tenant-runtime.sh  —  add a Fineract/MifosX tenant to a RUNNING instance
#                           without restarting the serving pods.
#
# *** NOT FOR PRODUCTION USE ***
# A dev/test script for Mifos Gazelle clusters only. It writes directly to
# Fineract's tenant store, runs Liquibase from a throw-away pod, and toggles
# scheduled jobs through the API, with no rollback if a phase fails part-way.
# `cleanup --yes` DROPS the tenant's database. Don't run it against a
# production Fineract, or any cluster holding data you need to keep.
#
# Experiment: prove that a running Fineract pod serves a brand-new tenant on
# its first request, provided the tenant's DB has been migrated out-of-band,
# and that the existing tenants keep being served while that happens.
#
# Why this works (checked against openmf/fineract:1.14.0, the Gazelle image):
#   * JdbcTenantDetailsService.loadTenantById() reads the tenant store live;
#     it is @Cacheable, and an unknown tenant throws, so the miss is not cached.
#   * TomcatJdbcDataSourcePerTenantService builds a tenant's Hikari pool
#     lazily on first request (computeIfAbsent).
#   * ONLY startup-bound pieces: TenantDatabaseUpgradeService (Liquibase,
#     afterPropertiesSet; the Gazelle pod runs with FINERACT_LIQUIBASE_ENABLED=false)
#     and JobSchedulerServiceImpl (job registration on ContextRefreshedEvent,
#     batch-manager mode only). The jobs can still be registered live: PUT /jobs/{id}
#     with a changed `active` flag creates the tenant's Quartz scheduler on demand.
#   So: we run Liquibase in a throw-away pod built from the live Deployment's
#   pod template (not selected by the Service, batch modes off, no init
#   containers), then hit the EXISTING pods with the new tenant header.
#
# Database: PostgreSQL (Gazelle default) and MySQL/MariaDB are both supported;
# the flavour is taken from FINERACT_HIKARI_JDBC_URL.
#
# Phases (run individually or `all`):
#   preflight  discover cluster objects, sanity checks, snapshot pod restarts
#   create     create DB + insert tenants/tenant_server_connections rows
#   migrate    run one-shot migration pod, wait for Liquibase, delete pod
#   verify     call the API on the EXISTING pods for the new tenant; confirm
#              pods did not restart; report job-scheduling status
#   jobs       register the new tenant's scheduled jobs on the running pod
#              (PUT /jobs/{id} active false→true creates its Quartz scheduler)
#   cleanup    remove tenant rows + DB (needs --yes)
#   all        preflight → create → migrate → verify → jobs, with an outage probe
#              (GET /offices for PROBE_TENANTS every PROBE_INTERVAL s) running
#              from before create until after verify
#
# Usage:   ./add-tenant-runtime.sh all
#          TENANT=tomtest ./add-tenant-runtime.sh verify
#          ./add-tenant-runtime.sh cleanup --yes
#
# Overrides (env vars; everything is auto-detected if unset):
#   TENANT=tomtest            tenant identifier (also the API header value)
#   TENANT_NAME="Tom Test"    display name
#   TENANT_DB=tomtest         schema/database name for the tenant DB
#   SOURCE_TENANT=default     existing tenant whose connection row is cloned
#   FINERACT_NS / FINERACT_DEPLOY / FINERACT_CONTAINER
#   DB_NS / DB_POD / DB_CONTAINER / DB_USER / DB_PASSWORD   (MYSQL_* also accepted)
#   API_USER=mifos API_PASS=password   (Fineract seeds these in new tenants)
#   LOCAL_PORT=18443          local port for kubectl port-forward
#   MIGRATE_TIMEOUT=900       seconds to wait for Liquibase
#   KEEP_MIGRATION_POD=1      don't delete the migration pod (for log review)
#   KEEP_INIT_CONTAINERS=1    keep the Deployment's init containers in the migration pod
#   PROBE_TENANTS="greenbank bluebank redbank"   tenants polled by the outage probe
#   PROBE_INTERVAL=1          seconds between probe rounds
#
# Requires: kubectl (context pointing at the Gazelle cluster), jq, curl.
# Safe to re-run: create/migrate check for existing state.
# =============================================================================
set -euo pipefail

PHASE="${1:-}"; shift || true
YES=0; [[ "${1:-}" == "--yes" ]] && YES=1

TENANT="${TENANT:-tomtest}"
TENANT_NAME="${TENANT_NAME:-Tom Test}"
TENANT_DB="${TENANT_DB:-$TENANT}"
SOURCE_TENANT="${SOURCE_TENANT:-default}"
API_USER="${API_USER:-mifos}"
API_PASS="${API_PASS:-password}"
LOCAL_PORT="${LOCAL_PORT:-18443}"
MIGRATE_TIMEOUT="${MIGRATE_TIMEOUT:-900}"
PROBE_TENANTS="${PROBE_TENANTS:-greenbank bluebank redbank}"
PROBE_INTERVAL="${PROBE_INTERVAL:-1}"
STATE_DIR="${STATE_DIR:-/tmp/fineract-tenant-$TENANT}"
MIG_POD="tenant-migrate-${TENANT//_/-}"
DB_NS="${DB_NS:-${MYSQL_NS:-}}"; DB_POD="${DB_POD:-${MYSQL_POD:-}}"
DB_CONTAINER="${DB_CONTAINER:-${MYSQL_CONTAINER:-}}"
DB_USER="${DB_USER:-${MYSQL_USER:-}}"; DB_PASSWORD="${DB_PASSWORD:-${MYSQL_PASSWORD:-}}"
mkdir -p "$STATE_DIR"

# ---------- helpers ----------------------------------------------------------
c_red=$'\e[31m'; c_grn=$'\e[32m'; c_yel=$'\e[33m'; c_blu=$'\e[34m'; c_off=$'\e[0m'
log()  { echo "${c_blu}==>${c_off} $*"; }
ok()   { echo "${c_grn} ✔${c_off} $*"; }
warn() { echo "${c_yel} !${c_off} $*" >&2; }
die()  { echo "${c_red} ✘ $*${c_off}" >&2; exit 1; }

[[ "$TENANT"    =~ ^[a-z0-9_]+$ ]] || die "TENANT must match ^[a-z0-9_]+\$"
[[ "$TENANT_DB" =~ ^[a-z0-9_]+$ ]] || die "TENANT_DB must match ^[a-z0-9_]+\$"
[[ "$SOURCE_TENANT" =~ ^[a-z0-9_]+$ ]] || die "SOURCE_TENANT must match ^[a-z0-9_]+\$"
for b in kubectl jq curl; do command -v "$b" >/dev/null || die "missing dependency: $b"; done

save() { printf '%s=%q\n' "$1" "$2" >> "$STATE_DIR/env"; }
load() { [[ -f "$STATE_DIR/env" ]] && source "$STATE_DIR/env" || true; }

# ---------- discovery --------------------------------------------------------
discover_fineract() {
  [[ -n "${FINERACT_DEPLOY:-}" && -n "${FINERACT_NS:-}" ]] || {
    # A Fineract server container is the one with FINERACT_HIKARI_* env vars.
    local hits
    hits=$(kubectl get deploy -A -o json | jq -r '
      .items[] | . as $d | .spec.template.spec.containers[]
      | select([.env[]?.name] | any(startswith("FINERACT_HIKARI")))
      | "\($d.metadata.namespace) \($d.metadata.name) \(.name) \(.image)"')
    [[ -n "$hits" ]] || die "no Fineract deployment found (looked for FINERACT_HIKARI_* env)"
    if (( $(wc -l <<<"$hits") > 1 )); then
      warn "multiple Fineract deployments found:"; sed 's/^/     /' <<<"$hits" >&2
      warn "using the first; set FINERACT_NS/FINERACT_DEPLOY to choose"
    fi
    read -r FINERACT_NS FINERACT_DEPLOY FINERACT_CONTAINER FINERACT_IMAGE <<<"$(head -1 <<<"$hits")"
  }
  FINERACT_CONTAINER="${FINERACT_CONTAINER:-$(kubectl get deploy -n "$FINERACT_NS" "$FINERACT_DEPLOY" -o json \
      | jq -r '.spec.template.spec.containers[0].name')}"
  FINERACT_IMAGE="${FINERACT_IMAGE:-$(kubectl get deploy -n "$FINERACT_NS" "$FINERACT_DEPLOY" -o json \
      | jq -r --arg c "$FINERACT_CONTAINER" '.spec.template.spec.containers[]|select(.name==$c)|.image')}"
}

fenv() {  # value of an env var inside the running Fineract container (resolves secretKeyRefs)
  kubectl exec -n "$FINERACT_NS" "deploy/$FINERACT_DEPLOY" -c "$FINERACT_CONTAINER" -- env 2>/dev/null \
    | sed -n "s/^$1=//p" | head -1
}

discover_db() {
  local jdbc host hits img_re pref
  jdbc=$(fenv FINERACT_HIKARI_JDBC_URL)
  case "$jdbc" in
    jdbc:postgresql:*)       DB_KIND=pg ;;
    jdbc:mysql:*|jdbc:mariadb:*) DB_KIND=mysql ;;
    *) die "unsupported FINERACT_HIKARI_JDBC_URL=$jdbc" ;;
  esac
  STORE_DB=$(sed -E 's#^jdbc:[a-z]+://[^/]+/([^?;]+).*#\1#' <<<"$jdbc")
  [[ -n "$STORE_DB" ]] || die "could not parse tenant-store DB from FINERACT_HIKARI_JDBC_URL=$jdbc"
  if [[ -z "$DB_POD" ]]; then
    host=$(sed -E 's#^jdbc:[a-z]+://([^:/]+).*#\1#' <<<"$jdbc")
    img_re=$([[ $DB_KIND == pg ]] && echo 'postgres' || echo 'mysql|mariadb')
    hits=$(kubectl get pods -A -o json | jq -r --arg re "$img_re" '
      .items[] | select(.status.phase=="Running") | . as $p | .spec.containers[]
      | select(.image | test($re; "i")) | select(.image | test("exporter|metrics";"i") | not)
      | "\($p.metadata.namespace) \($p.metadata.name) \(.name)"')
    [[ -n "$hits" ]] || die "no running $img_re pod found; set DB_NS/DB_POD"
    # prefer a pod whose name starts with the first label of the JDBC host
    # (and whose namespace matches the second label, e.g. postgres.infra.svc...)
    local h1 h2; h1=${host%%.*}; h2=$(cut -d. -f2 <<<"$host")
    pref=$(grep -E "^$h2 $h1[^ ]* " <<<"$hits" | head -1 || true)
    [[ -n "$pref" ]] || pref=$(grep -E " $h1[^ ]* " <<<"$hits" | head -1 || true)
    read -r DB_NS DB_POD DB_CONTAINER <<<"${pref:-$(head -1 <<<"$hits")}"
  fi
  DB_CONTAINER="${DB_CONTAINER:-$(kubectl get pod -n "$DB_NS" "$DB_POD" -o jsonpath='{.spec.containers[0].name}')}"
  if [[ -z "$DB_USER" ]]; then
    local creds
    if [[ $DB_KIND == pg ]]; then
      creds=$(kubectl exec -n "$DB_NS" "$DB_POD" -c "$DB_CONTAINER" -- sh -c \
        'printf "%s %s" "${POSTGRES_USER:-postgres}" "${POSTGRES_PASSWORD:-}"' 2>/dev/null || true)
    else
      creds=$(kubectl exec -n "$DB_NS" "$DB_POD" -c "$DB_CONTAINER" -- sh -c \
        'printf "root %s" "${MYSQL_ROOT_PASSWORD:-${MARIADB_ROOT_PASSWORD:-}}"' 2>/dev/null || true)
    fi
    read -r DB_USER DB_PASSWORD <<<"$creds"
    if [[ -z "${DB_PASSWORD:-}" ]]; then
      warn "no admin password in DB pod env; falling back to Fineract's Hikari credentials"
      DB_USER=$(fenv FINERACT_HIKARI_USERNAME); DB_PASSWORD=$(fenv FINERACT_HIKARI_PASSWORD)
    fi
  fi
}

# db_exec <database|""> "<statements>"  -> tab-separated rows, no header, stops on first error
db_exec() {
  if [[ $DB_KIND == pg ]]; then
    kubectl exec -i -n "$DB_NS" "$DB_POD" -c "$DB_CONTAINER" -- \
      env PGPASSWORD="$DB_PASSWORD" psql -h 127.0.0.1 -U "$DB_USER" -d "${1:-postgres}" \
      -v ON_ERROR_STOP=1 -X -q -A -t -F $'\t' <<<"$2"
  else
    kubectl exec -i -n "$DB_NS" "$DB_POD" -c "$DB_CONTAINER" -- \
      env MYSQL_PWD="$DB_PASSWORD" DB="$1" sh -c \
      'c=$(command -v mysql || command -v mariadb); exec $c -h127.0.0.1 -u"$0" -N -B ${DB:+-D "$DB"}' "$DB_USER" <<<"$2"
  fi
}
store() { db_exec "$STORE_DB" "$1"; }                # query the tenant store
qi()    { [[ $DB_KIND == pg ]] && printf '"%s"' "$1" || printf '`%s`' "$1"; }  # quote identifier
db_exists() {
  if [[ $DB_KIND == pg ]]; then [[ -n "$(db_exec "" "SELECT 1 FROM pg_database WHERE datname='$1'")" ]]
  else [[ -n "$(db_exec "" "SELECT 1 FROM information_schema.SCHEMATA WHERE SCHEMA_NAME='$1'")" ]]; fi
}
table_count() {
  db_exists "$1" || { echo 0; return; }
  if [[ $DB_KIND == pg ]]; then db_exec "$1" "SELECT count(*) FROM information_schema.tables WHERE table_schema='public'"
  else db_exec "" "SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA='$1'"; fi
}
store_columns() {  # store_columns <table>  -> column names except id, one per line, in order
  local f; f=$([[ $DB_KIND == pg ]] && echo "table_catalog=current_database() AND table_schema='public'" \
                                     || echo "table_schema=DATABASE()")
  store "SELECT column_name FROM information_schema.columns WHERE $f AND table_name='$1'
         AND column_name<>'id' ORDER BY ordinal_position"
}

discover_all() {
  discover_fineract; discover_db
  CTX_PATH=$(fenv FINERACT_SERVER_SERVLET_CONTEXT_PATH); CTX_PATH="${CTX_PATH:-/fineract-provider}"
  SSL=$(fenv FINERACT_SERVER_SSL_ENABLED); SSL="${SSL:-true}"
  CPORT=$(fenv FINERACT_SERVER_PORT); CPORT="${CPORT:-$([[ $SSL == true ]] && echo 8443 || echo 8080)}"
  SCHEME=$([[ $SSL == true ]] && echo https || echo http)
}

pod_snapshot() {  # name restarts startTime for pods of the Fineract deployment
  local sel
  sel=$(kubectl get deploy -n "$FINERACT_NS" "$FINERACT_DEPLOY" -o json \
        | jq -r '.spec.selector.matchLabels|to_entries|map("\(.key)=\(.value)")|join(",")')
  kubectl get pods -n "$FINERACT_NS" -l "$sel" -o json | jq -r '
    .items[] | select(.metadata.name|startswith("tenant-migrate")|not)
    | "\(.metadata.name) restarts=\([.status.containerStatuses[]?.restartCount]|add) started=\(.status.startTime)"' | sort
}

# ---------- port-forward + API ----------------------------------------------
PF_PID=""; PROBE_PID=""
cleanup_bg() {
  [[ -n "$PROBE_PID" ]] && kill "$PROBE_PID" 2>/dev/null || true
  [[ -n "$PF_PID" ]] && kill "$PF_PID" 2>/dev/null || true
}
trap cleanup_bg EXIT
pf_alive() { [[ -n "$PF_PID" ]] && kill -0 "$PF_PID" 2>/dev/null; }
pf_start() {
  pf_alive && return 0
  kubectl port-forward -n "$FINERACT_NS" "deploy/$FINERACT_DEPLOY" "$LOCAL_PORT:$CPORT" >"$STATE_DIR/pf.log" 2>&1 &
  PF_PID=$!
  for _ in $(seq 1 30); do
    curl -sk -o /dev/null "$SCHEME://127.0.0.1:$LOCAL_PORT/" && return 0; sleep 1
  done
  die "port-forward did not come up; see $STATE_DIR/pf.log"
}
api_put() {  # api_put <tenant> <path> <json>  -> prints HTTP code
  curl -sk --max-time 15 -o /dev/null -w '%{http_code}' -X PUT -u "$API_USER:$API_PASS" \
       -H "Fineract-Platform-TenantId: $1" -H 'Content-Type: application/json' \
       "$SCHEME://127.0.0.1:$LOCAL_PORT$CTX_PATH/api/v1/$2" -d "$3" || true
}
pf_stop() { [[ "${KEEP_PF:-0}" == 1 ]] && return 0; pf_alive && kill "$PF_PID" 2>/dev/null; PF_PID=""; }
api() {  # api <tenant> <path>  -> prints "HTTP_CODE<TAB>body"
  local out code
  out=$(curl -sk --max-time 15 -w $'\n%{http_code}' -u "$API_USER:$API_PASS" \
        -H "Fineract-Platform-TenantId: $1" -H 'Content-Type: application/json' \
        "$SCHEME://127.0.0.1:$LOCAL_PORT$CTX_PATH/api/v1/$2" || true)
  code=$(tail -1 <<<"$out"); printf '%s\t%s\n' "$code" "$(sed '$d' <<<"$out")"
}

# ---------- outage probe -----------------------------------------------------
probe_start() {
  : > "$STATE_DIR/probe.log"
  ( while :; do
      for t in $PROBE_TENANTS; do
        c=$(curl -sk --max-time 5 -o /dev/null -w '%{http_code}' -u "$API_USER:$API_PASS" \
              -H "Fineract-Platform-TenantId: $t" "$SCHEME://127.0.0.1:$LOCAL_PORT$CTX_PATH/api/v1/offices" || true)
        printf '%s %s %s\n' "$(date +%T)" "$t" "${c:-000}" >> "$STATE_DIR/probe.log"
      done
      sleep "$PROBE_INTERVAL"
    done ) &
  PROBE_PID=$!
  ok "outage probe running (tenants: $PROBE_TENANTS; log $STATE_DIR/probe.log)"
}
probe_report() {
  [[ -n "$PROBE_PID" ]] && { kill "$PROBE_PID" 2>/dev/null || true; PROBE_PID=""; }
  log "Outage probe: existing tenants during create/migrate/verify"
  local total bad
  total=$(wc -l < "$STATE_DIR/probe.log"); bad=$(awk '$3!=200' "$STATE_DIR/probe.log" | wc -l)
  for t in $PROBE_TENANTS; do
    awk -v t="$t" '$2==t{n++; if($3==200)g++} END{printf "     %-12s %d requests, %d OK\n", t, n, g}' "$STATE_DIR/probe.log"
  done
  if (( total > 0 && bad == 0 )); then ok "no failed request in $total — no outage observed"
  else warn "$bad of $total probe requests were not HTTP 200:"; awk '$3!=200' "$STATE_DIR/probe.log" | head -20 | sed 's/^/     /'; fi
}

# ---------- phases -----------------------------------------------------------
phase_preflight() {
  rm -f "$STATE_DIR/env"
  log "Discovering cluster objects"
  discover_all
  ok "Fineract  : $FINERACT_NS/deploy/$FINERACT_DEPLOY (container $FINERACT_CONTAINER)"
  ok "Image     : $FINERACT_IMAGE"
  ok "API       : $SCHEME://<pod>:$CPORT$CTX_PATH"
  ok "Database  : $DB_KIND on $DB_NS/$DB_POD (container $DB_CONTAINER, user $DB_USER)"
  ok "Store DB  : $STORE_DB"
  for v in FINERACT_MODE_READ_ENABLED FINERACT_MODE_WRITE_ENABLED FINERACT_MODE_BATCH_WORKER_ENABLED \
           FINERACT_MODE_BATCH_MANAGER_ENABLED FINERACT_LIQUIBASE_ENABLED; do
    echo "     $v=$(fenv $v || true)  (empty = default true)"
  done

  log "Existing tenants"
  store "SELECT t.identifier, c.schema_name, t.oltp_id FROM tenants t
         JOIN tenant_server_connections c ON c.id=t.oltp_id ORDER BY t.id;" | sed 's/^/     /'
  [[ -n "$(store "SELECT 1 FROM tenants WHERE identifier='$SOURCE_TENANT'")" ]] \
    || die "SOURCE_TENANT '$SOURCE_TENANT' not found; set SOURCE_TENANT to one listed above"
  [[ -z "$(store "SELECT 1 FROM tenants WHERE identifier='$TENANT'")" ]] \
    || warn "tenant '$TENANT' already registered (create will skip; run cleanup --yes to start over)"
  ! db_exists "$TENANT_DB" || warn "database '$TENANT_DB' already exists"

  log "Snapshotting Fineract pods (to prove no restart later)"
  pod_snapshot | tee "$STATE_DIR/pods.before" | sed 's/^/     /'

  log "Baseline API call for tenant '$TENANT' (expected to FAIL now)"
  pf_start
  local r; r=$(api "$TENANT" offices); echo "     HTTP $(cut -f1 <<<"$r"): $(cut -f2- <<<"$r" | head -c 200)"
  r=$(api "$SOURCE_TENANT" offices); echo "     source tenant '$SOURCE_TENANT' → HTTP $(cut -f1 <<<"$r")"
  pf_stop

  for k in FINERACT_NS FINERACT_DEPLOY FINERACT_CONTAINER FINERACT_IMAGE DB_KIND DB_NS DB_POD \
           DB_CONTAINER DB_USER DB_PASSWORD STORE_DB CTX_PATH SSL CPORT SCHEME; do save "$k" "${!k}"; done
  ok "preflight done; state in $STATE_DIR"
}

create_database() {
  local src_schema="$1" src_user="$2"
  if db_exists "$TENANT_DB"; then warn "database $TENANT_DB already exists — reusing it"; return 0; fi
  if [[ $DB_KIND == pg ]]; then
    local enc coll ctype owner
    IFS=$'\t' read -r enc coll ctype owner <<<"$(db_exec "" "SELECT pg_encoding_to_char(encoding), datcollate,
        datctype, pg_get_userbyid(datdba) FROM pg_database WHERE datname='$src_schema'")"
    [[ -n "$enc" ]] || die "source tenant DB '$src_schema' not found"
    db_exec "" "CREATE DATABASE $(qi "$TENANT_DB") OWNER $(qi "$owner") ENCODING '$enc'
                LC_COLLATE '$coll' LC_CTYPE '$ctype' TEMPLATE template0;"
    ok "database $TENANT_DB (owner $owner, $enc, $coll)"
  else
    local cs coll
    read -r cs coll <<<"$(db_exec "" "SELECT DEFAULT_CHARACTER_SET_NAME, DEFAULT_COLLATION_NAME
        FROM information_schema.SCHEMATA WHERE SCHEMA_NAME='$src_schema';")"
    db_exec "" "CREATE DATABASE IF NOT EXISTS \`$TENANT_DB\` CHARACTER SET $cs COLLATE $coll;"
    ok "database $TENANT_DB ($cs/$coll)"
    if [[ "$DB_USER" == root && -n "$src_user" && "$src_user" != root ]]; then
      log "Granting '$src_user' access to $TENANT_DB"
      while read -r h; do
        [[ -n "$h" ]] && db_exec "" "GRANT ALL PRIVILEGES ON \`$TENANT_DB\`.* TO '$src_user'@'$h';"
      done < <(db_exec "" "SELECT host FROM mysql.user WHERE user='$src_user';")
      db_exec "" "FLUSH PRIVILEGES;"
    fi
  fi
}

phase_create() {
  load; [[ -n "${STORE_DB:-}" ]] || die "run preflight first"
  if [[ -n "$(store "SELECT 1 FROM tenants WHERE identifier='$TENANT'")" ]]; then
    warn "tenant '$TENANT' already registered — skipping create"; return 0
  fi

  log "Creating database '$TENANT_DB' (encoding/collation cloned from source tenant DB)"
  local src_schema src_user
  IFS=$'\t' read -r src_schema src_user <<<"$(store "SELECT c.schema_name, c.schema_username
      FROM tenants t JOIN tenant_server_connections c ON c.id=t.oltp_id
      WHERE t.identifier='$SOURCE_TENANT';")"
  create_database "$src_schema" "$src_user"

  log "Registering tenant '$TENANT' in $STORE_DB (cloning '$SOURCE_TENANT' connection row)"
  # Build column lists dynamically so this survives schema differences across Fineract versions.
  local conn_cols conn_sel ten_cols ten_sel col
  conn_cols=$(store_columns tenant_server_connections | while read -r col; do qi "$col"; echo; done | paste -sd, -)
  conn_sel=$(store_columns tenant_server_connections | while read -r col; do
    case "$col" in
      schema_name)          echo "'$TENANT_DB'" ;;
      readonly_schema_name) echo "CASE WHEN c.readonly_schema_name IS NULL OR c.readonly_schema_name='' THEN c.readonly_schema_name ELSE '$TENANT_DB' END" ;;
      *)                    echo "c.$(qi "$col")" ;;
    esac; done | paste -sd, -)
  ten_cols=$(store_columns tenants | while read -r col; do qi "$col"; echo; done | paste -sd, -)
  ten_sel=$(store_columns tenants | while read -r col; do
    case "$col" in
      identifier)                                  echo "'$TENANT'" ;;
      name)                                        echo "'${TENANT_NAME//\'/\'\'}'" ;;
      oltp_id|report_id)                           echo "__CID__" ;;
      joined_date|created_date|lastmodified_date)  echo "NOW()" ;;
      *)                                           echo "t.$(qi "$col")" ;;
    esac; done | paste -sd, -)

  if [[ $DB_KIND == pg ]]; then
    # Identity sequences can lag behind ids that were inserted explicitly by a seed
    # dump (Gazelle's store: 4 tenants, sequences at 2). Move them up to max(id) first.
    # Only ever moves a sequence forward.
    local t seq
    for t in tenant_server_connections tenants; do
      seq=$(store "SELECT pg_get_serial_sequence('$t','id')")
      [[ -n "$seq" ]] || continue
      store "SELECT setval('$seq', GREATEST((SELECT COALESCE(max(id),1) FROM $t), (SELECT last_value FROM $seq)));" >/dev/null
    done
    store "WITH newc AS (
             INSERT INTO tenant_server_connections ($conn_cols)
             SELECT $conn_sel FROM tenant_server_connections c
             JOIN tenants t ON t.oltp_id=c.id WHERE t.identifier='$SOURCE_TENANT'
             RETURNING id)
           INSERT INTO tenants ($ten_cols)
           SELECT ${ten_sel//__CID__/newc.id} FROM tenants t, newc WHERE t.identifier='$SOURCE_TENANT';" >/dev/null
  else
    store "START TRANSACTION;
      INSERT INTO tenant_server_connections ($conn_cols)
        SELECT $conn_sel FROM tenant_server_connections c
        JOIN tenants t ON t.oltp_id=c.id WHERE t.identifier='$SOURCE_TENANT';
      SET @cid = LAST_INSERT_ID();
      INSERT INTO tenants ($ten_cols)
        SELECT ${ten_sel//__CID__/@cid} FROM tenants t WHERE t.identifier='$SOURCE_TENANT';
      COMMIT;"
  fi
  local out
  out=$(store "SELECT t.id, t.identifier, c.id, c.schema_name FROM tenants t
               JOIN tenant_server_connections c ON c.id=t.oltp_id WHERE t.identifier='$TENANT';")
  [[ -n "$out" ]] || die "tenant insert failed"
  ok "registered: $(tr '\t' ' ' <<<"$out")   (tenant_id identifier conn_id schema)"
}

phase_migrate() {
  load; [[ -n "${FINERACT_DEPLOY:-}" ]] || die "run preflight first"
  local tables
  tables=$(table_count "$TENANT_DB")
  log "Tenant DB '$TENANT_DB' currently has $tables tables"

  log "Launching one-shot migration pod '$MIG_POD' from $FINERACT_DEPLOY's pod template"
  kubectl delete pod -n "$FINERACT_NS" "$MIG_POD" --ignore-not-found --wait=true >/dev/null
  # Same image/env/volumes as the live deployment, but:
  #  - different labels → the Service does NOT route traffic to it
  #  - write mode on (required for Liquibase), batch manager/worker off (no job scheduling)
  #  - Liquibase forced on, probes removed, restartPolicy Never
  #  - init containers dropped (Gazelle's fetch the reporting plugin from SourceForge and
  #    touch the default tenant only; Liquibase needs neither) unless KEEP_INIT_CONTAINERS=1
  kubectl get deploy -n "$FINERACT_NS" "$FINERACT_DEPLOY" -o json | jq \
    --arg name "$MIG_POD" --arg ns "$FINERACT_NS" --arg c "$FINERACT_CONTAINER" \
    --arg keepinit "${KEEP_INIT_CONTAINERS:-0}" '
    def setenv($k; $v): (.env // []) | map(select(.name != $k)) + [{name: $k, value: $v}];
    {apiVersion: "v1", kind: "Pod",
     metadata: {name: $name, namespace: $ns,
                labels: {"app.kubernetes.io/name": "fineract-tenant-migrate"}},
     spec: (.spec.template.spec
       | .restartPolicy = "Never"
       | if $keepinit == "1" then . else del(.initContainers) end
       | .containers |= map(
           del(.livenessProbe, .readinessProbe, .startupProbe)
           | if .name == $c then
               .env = (setenv("FINERACT_LIQUIBASE_ENABLED"; "true")) |
               .env = (setenv("FINERACT_MODE_WRITE_ENABLED"; "true")) |
               .env = (setenv("FINERACT_MODE_READ_ENABLED"; "true")) |
               .env = (setenv("FINERACT_MODE_BATCH_MANAGER_ENABLED"; "false")) |
               .env = (setenv("FINERACT_MODE_BATCH_WORKER_ENABLED"; "false"))
             else . end))}' > "$STATE_DIR/migrate-pod.json"
  kubectl apply -f "$STATE_DIR/migrate-pod.json" >/dev/null
  ok "pod created (manifest: $STATE_DIR/migrate-pod.json)"

  log "Waiting for Liquibase on tenant '$TENANT' (timeout ${MIGRATE_TIMEOUT}s)"
  local t0=$SECONDS logs phase
  while :; do
    phase=$(kubectl get pod -n "$FINERACT_NS" "$MIG_POD" -o jsonpath='{.status.phase}' 2>/dev/null || true)
    logs=$(kubectl logs -n "$FINERACT_NS" "$MIG_POD" -c "$FINERACT_CONTAINER" 2>/dev/null || true)
    if grep -q "Upgrade for tenant $TENANT has finished" <<<"$logs"; then echo; ok "Liquibase finished for $TENANT"; break; fi
    if grep -qE "Exception while upgrading tenant $TENANT|Error while migrating the schema|APPLICATION FAILED TO START" <<<"$logs" \
       || [[ "$phase" == Failed ]]; then
      echo; echo "$logs" | tail -60 >&2; die "migration failed (full log: kubectl logs -n $FINERACT_NS $MIG_POD)"
    fi
    if grep -qE "Started [A-Za-z]+ in [0-9.]+ seconds" <<<"$logs"; then
      echo; warn "app started without the expected per-tenant log line (older Fineract?) — checking DB directly"; break
    fi
    (( SECONDS - t0 > MIGRATE_TIMEOUT )) && { echo; echo "$logs" | tail -40 >&2; die "timed out"; }
    printf '\r     %3ds  pod=%s  log lines=%s ' $((SECONDS-t0)) "${phase:-Pending}" "$(wc -l <<<"$logs")"
    sleep 5
  done
  echo "$logs" | grep -E "Upgrade for tenant|Tenant store upgrade|Tenant upgrades" | tail -12 | sed 's/^/     /'
  echo "$logs" > "$STATE_DIR/migrate-pod.log"

  tables=$(table_count "$TENANT_DB")
  local cl users
  cl=$(db_exec "$TENANT_DB" "SELECT COUNT(*) FROM DATABASECHANGELOG;" 2>/dev/null || echo 0)
  users=$(db_exec "$TENANT_DB" "SELECT username FROM m_appuser;" 2>/dev/null | paste -sd, - || echo "?")
  ok "$TENANT_DB now: $tables tables, $cl changesets, appusers: $users"
  (( tables > 100 )) || die "tenant DB looks un-migrated"

  if [[ "${KEEP_MIGRATION_POD:-0}" == 1 ]]; then warn "leaving $MIG_POD running (KEEP_MIGRATION_POD=1)"
  else kubectl delete pod -n "$FINERACT_NS" "$MIG_POD" --wait=false >/dev/null; ok "migration pod deleted"; fi
}

phase_verify() {
  load; [[ -n "${FINERACT_DEPLOY:-}" ]] || die "run preflight first"
  log "Calling the EXISTING Fineract pods for tenant '$TENANT'"
  pf_start
  local r code body
  r=$(api "$TENANT" offices); code=$(cut -f1 <<<"$r"); body=$(cut -f2- <<<"$r")
  echo "     GET /offices  → HTTP $code"
  echo "     $(head -c 300 <<<"$body")"
  if [[ "$code" == 200 ]]; then ok "new tenant served by running pods"
  else warn "expected 200. If 401: credentials differ (API_USER/API_PASS). If tenant invalid: check tenants row."; fi

  r=$(api "$TENANT" "users"); echo "     GET /users    → HTTP $(cut -f1 <<<"$r")"
  r=$(api "$SOURCE_TENANT" offices); echo "     source tenant '$SOURCE_TENANT' GET /offices → HTTP $(cut -f1 <<<"$r") (should be unaffected)"

  log "Job scheduling status (expected: NOT scheduled for the new tenant until batch manager restarts)"
  for t in "$TENANT" "$SOURCE_TENANT"; do
    r=$(api "$t" jobs)
    if [[ "$(cut -f1 <<<"$r")" == 200 ]]; then
      cut -f2- <<<"$r" | jq -r --arg t "$t" '
        "     \($t): \(length) jobs, \([.[]|select(.active==true)]|length) active, \([.[]|select(.nextRunTime!=null)]|length) with nextRunTime"'
    else echo "     $t: GET /jobs → HTTP $(cut -f1 <<<"$r")"; fi
  done
  pf_stop

  log "Did any Fineract pod restart?"
  pod_snapshot > "$STATE_DIR/pods.after"
  if diff -u "$STATE_DIR/pods.before" "$STATE_DIR/pods.after" >/dev/null; then
    ok "no — identical pod names, restart counts and start times:"; sed 's/^/     /' "$STATE_DIR/pods.after"
  else
    warn "pod set changed:"; diff -u "$STATE_DIR/pods.before" "$STATE_DIR/pods.after" | sed 's/^/     /' || true
  fi
  echo
  echo "     The new tenant's scheduled jobs are not registered yet: run the 'jobs' phase"
  echo "     (no restart needed), or restart the pod(s) running batch-manager mode."
}

phase_jobs() {
  load; [[ -n "${FINERACT_DEPLOY:-}" ]] || die "run preflight first"
  # Job registration normally happens once, at startup (JobSchedulerServiceImpl on
  # ContextRefreshedEvent). But PUT /jobs/{id} with a real change to `active` or
  # `cronExpression` calls JobRegisterServiceImpl.rescheduleJob(), whose getScheduler()
  # creates the tenant's Quartz scheduler on demand. Toggling active false→true on each
  # active job therefore schedules it on the running pod and leaves the job row as it was.
  log "Scheduling '$TENANT' jobs on the running pod (toggle active false→true)"
  pf_start
  local r ids id n=0 failed=0
  r=$(api "$TENANT" jobs); [[ "$(cut -f1 <<<"$r")" == 200 ]] || die "GET /jobs → HTTP $(cut -f1 <<<"$r")"
  ids=$(cut -f2- <<<"$r" | jq -r '.[] | select(.active==true and .nextRunTime==null) | .jobId')
  for id in $ids; do
    if [[ "$(api_put "$TENANT" "jobs/$id" '{"active":false}')" == 200 && \
          "$(api_put "$TENANT" "jobs/$id" '{"active":true}')"  == 200 ]]; then n=$((n+1))
    else failed=$((failed+1)); warn "job $id: toggle failed"; fi
  done
  r=$(api "$TENANT" jobs)
  cut -f2- <<<"$r" | jq -r --arg t "$TENANT" '
    "     \($t): \(length) jobs, \([.[]|select(.active==true)]|length) active, \([.[]|select(.nextRunTime!=null)]|length) with nextRunTime"'
  pf_stop
  (( failed == 0 )) && ok "$n jobs scheduled without a restart" || warn "$failed jobs could not be scheduled"
}

phase_cleanup() {
  load; [[ -n "${STORE_DB:-}" ]] || { discover_all; }
  (( YES )) || die "cleanup drops database '$TENANT_DB' and removes tenant '$TENANT'. Re-run with: cleanup --yes"
  log "Removing tenant '$TENANT' and database '$TENANT_DB'"
  kubectl delete pod -n "$FINERACT_NS" "$MIG_POD" --ignore-not-found --wait=false >/dev/null || true
  if [[ $DB_KIND == pg ]]; then
    store "BEGIN;
      CREATE TEMP TABLE gone ON COMMIT DROP AS
        SELECT oltp_id AS id FROM tenants WHERE identifier='$TENANT'
        UNION SELECT report_id FROM tenants WHERE identifier='$TENANT';
      DELETE FROM tenants WHERE identifier='$TENANT';
      DELETE FROM tenant_server_connections WHERE id IN (SELECT id FROM gone)
        AND id NOT IN (SELECT oltp_id FROM tenants) AND id NOT IN (SELECT report_id FROM tenants);
      COMMIT;"
    # WITH (FORCE) drops the live pod's idle Hikari connections to this (test) tenant DB.
    db_exec "" "DROP DATABASE IF EXISTS $(qi "$TENANT_DB") WITH (FORCE);"
  else
    store "START TRANSACTION;
      SELECT oltp_id, report_id INTO @o, @r FROM tenants WHERE identifier='$TENANT';
      DELETE FROM tenants WHERE identifier='$TENANT';
      DELETE FROM tenant_server_connections
        WHERE id IN (@o, @r) AND id NOT IN (SELECT oltp_id FROM tenants)
                             AND id NOT IN (SELECT COALESCE(report_id,-1) FROM tenants);
      COMMIT;
      DROP DATABASE IF EXISTS \`$TENANT_DB\`;"
  fi
  rm -rf "$STATE_DIR"
  ok "removed. Note: running pods still hold a cached tenant entry + Hikari pool for '$TENANT'"
  warn "until they restart; requests for it will now fail at the DB layer, and if the 'jobs' phase"
  warn "ran, its Quartz jobs keep firing (and failing) on schedule. Restart Fineract to clear both."
}

phase_all() {
  phase_preflight
  KEEP_PF=1; pf_start; probe_start
  phase_create; phase_migrate; phase_verify; phase_jobs
  probe_report
  KEEP_PF=0; pf_stop
}

case "$PHASE" in
  preflight) phase_preflight ;;
  create)    phase_create ;;
  migrate)   phase_migrate ;;
  verify)    phase_verify ;;
  jobs)      phase_jobs ;;
  cleanup)   phase_cleanup ;;
  all)       phase_all ;;
  *) sed -n '2,61p' "$0"; exit 1 ;;
esac
