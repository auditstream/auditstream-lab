#!/usr/bin/env bash
# Pre-release compatibility gauntlet. For each requested PostgreSQL major, in order, starts a clean
# lab stack and runs the fresh-user flow (scripts/bootstrap.sh and scripts/smoke-interactive.sh),
# the soak oracle (soak/run.sh) and the v0.1.0 upgrade check (scripts/upgrade-check.sh), then tears
# the stack down with `docker compose down -v`. Stops at the first failed step and exits non-zero,
# after writing the Markdown report for what ran.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"

PG_VERSIONS="15,17,19"
SOAK_SECONDS=120
REPORT="release-verification-report.md"
JS_VERSION=""
INVOCATION="./gauntlet.sh"

usage() {
  cat <<'EOUSAGE'
Usage: ./gauntlet.sh [OPTIONS]

Options:
  --pg-versions <list>    PostgreSQL majors to run in order, comma-separated (default: 15,17,19)
  --soak-seconds <secs>   Soak duration for each PostgreSQL version (default: 120)
  --report <path>         Markdown report path (default: release-verification-report.md)
  --js-version <version>  Install @auditstream/{node,drizzle,prisma} at this npm version
                          (default: the versions that the apps' package.json ranges resolve to)
  -h, --help              Show this help message

The CLI comes from AUDITSTREAM_BIN, else the GitHub Release AUDITSTREAM_VERSION, else the latest
GitHub Release (downloaded again on every run). AUDITSTREAM_JS_TGZ_DIR installs local tarballs.
EOUSAGE
}

require_arg_value() {
  local flag="$1"
  local remaining="$2"
  local val="${3:-}"
  if [[ "$remaining" -lt 2 || -z "$val" ]]; then
    echo "ERROR: ${flag} requires a non-empty value" >&2
    exit 2
  fi
}

while [[ "$#" -gt 0 ]]; do
  case "$1" in
    --pg-versions)
      require_arg_value "$1" "$#" "${2:-}"
      PG_VERSIONS="$2"
      INVOCATION+=" --pg-versions $2"
      shift 2
      ;;
    --soak-seconds)
      require_arg_value "$1" "$#" "${2:-}"
      SOAK_SECONDS="$2"
      INVOCATION+=" --soak-seconds $2"
      shift 2
      ;;
    --report)
      require_arg_value "$1" "$#" "${2:-}"
      REPORT="$2"
      INVOCATION+=" --report $2"
      shift 2
      ;;
    --js-version)
      require_arg_value "$1" "$#" "${2:-}"
      JS_VERSION="$2"
      INVOCATION+=" --js-version $2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "ERROR: unknown argument '$1'" >&2
      usage >&2
      exit 2
      ;;
  esac
done

PG_LIST=()
IFS=',' read -r -a pg_items <<<"${PG_VERSIONS// /}"
for pg in ${pg_items[@]+"${pg_items[@]}"}; do
  if [[ ! "$pg" =~ ^[1-9][0-9]?$ ]]; then
    echo "ERROR: --pg-versions must list PostgreSQL majors such as 15,17,19 (got '${PG_VERSIONS}')" >&2
    exit 2
  fi
  PG_LIST+=("$pg")
done
if [[ "${#PG_LIST[@]}" -eq 0 ]]; then
  echo "ERROR: --pg-versions must name at least one PostgreSQL major" >&2
  exit 2
fi
if [[ ! "$SOAK_SECONDS" =~ ^[1-9][0-9]{0,5}$ ]]; then
  echo "ERROR: --soak-seconds must be an integer between 1 and 999999 (got '${SOAK_SECONDS}')" >&2
  exit 2
fi
if [[ -n "$JS_VERSION" && ! "$JS_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?$ ]]; then
  echo "ERROR: --js-version must be an exact version such as 0.7.1 (got '${JS_VERSION}')" >&2
  exit 2
fi
if [[ "$REPORT" == */ || -d "$REPORT" ]]; then
  echo "ERROR: --report must be a file path, not a directory (got '${REPORT}')" >&2
  exit 2
fi
case "$REPORT" in
  /*) ;;
  *) REPORT="${PWD}/${REPORT}" ;;
esac

# shellcheck source=scripts/common.sh
source "${SCRIPT_DIR}/scripts/common.sh"

require_cmd docker
require_cmd psql
require_cmd jq
require_cmd node
require_cmd pnpm
require_cmd curl

if [[ -n "$JS_VERSION" ]]; then
  require_cmd npm
  if [[ -n "${AUDITSTREAM_JS_TGZ_DIR:-}" ]]; then
    echo "ERROR: --js-version and AUDITSTREAM_JS_TGZ_DIR cannot be used together" >&2
    exit 2
  fi
fi

# docker compose reads docker-compose.yml and .env from the current directory.
cd "$LAB_ROOT"

GAUNTLET_DIR="${LAB_ROOT}/.tmp/gauntlet"
LOG_DIR="${GAUNTLET_DIR}/logs"
RESULTS_FILE="${GAUNTLET_DIR}/results.tsv"
JS_VERSIONS_FILE="${GAUNTLET_DIR}/js-versions.txt"

# Its own Compose project, so the gauntlet never removes the volumes of a lab started by hand.
export COMPOSE_PROJECT_NAME="${COMPOSE_PROJECT_NAME:-auditstream-lab-gauntlet}"

STARTED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
LAB_REV="unknown"
CLI_VERSION="not resolved"
CLI_SOURCE="not resolved"
CLI_SHA256="not computed"
JS_SOURCE="npm registry ${NPM_REGISTRY}, the versions that the apps' package.json ranges resolve to"
STACK_UP=0
CURRENT_PG=""
CURRENT_STEP=""
FAILED_STEP=""
FAILED_LOG=""
FAILED_STATUS=""

record() {
  printf '%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" "$5" >> "$RESULTS_FILE"
}

# Prints "status<TAB>seconds<TAB>exit" of a step, or nothing when it did not run.
result_of() {
  awk -F '\t' -v pg="$1" -v step="$2" '$1 == pg && $2 == step { print $3 "\t" $4 "\t" $5 }' "$RESULTS_FILE" 2>/dev/null | tail -n 1
}

# Runs one step with its output on the console and in its log, and records the outcome.
run_step() {
  local pg="$1"
  local step="$2"
  shift 2
  local log="${LOG_DIR}/pg${pg}-${step}.log"
  local started status=0
  echo ""
  echo "=== PostgreSQL ${pg}: ${step} ==="
  CURRENT_STEP="$step"
  started="$(date +%s)"
  "$@" 2>&1 | tee "$log" || status=$?
  if [[ "$status" -eq 0 ]]; then
    record "$pg" "$step" PASS "$(($(date +%s) - started))" 0
  else
    record "$pg" "$step" FAIL "$(($(date +%s) - started))" "$status"
    FAILED_STEP="PostgreSQL ${pg}: ${step}"
    FAILED_LOG="$log"
    FAILED_STATUS="$status"
  fi
  CURRENT_STEP=""
  return "$status"
}

# Runs in a pipeline (a subshell where set -e does not apply), so every command checks its status.
compose_up() {
  docker compose down -v --remove-orphans || return
  docker compose up -d --wait || return
  wait_for_sql "PostgreSQL (lab_drizzle)" "$ADMIN_URL_DRIZZLE" || return
  psql -X "$ADMIN_URL_DRIZZLE" -Atc 'SHOW server_version' > "${GAUNTLET_DIR}/server-pg${PG_VERSION}.txt" || return
}

compose_down() {
  local pg="$1"
  local log="${LOG_DIR}/pg${pg}-teardown.log"
  if docker compose down -v --remove-orphans >"$log" 2>&1; then
    STACK_UP=0
    return 0
  fi
  cat "$log" >&2
  return 1
}

record_js_versions() {
  local pkg_json
  for pkg_json in "${RUN_ROOT}"/hono-drizzle/node_modules/@auditstream/*/package.json \
    "${RUN_ROOT}"/prisma-api/node_modules/@auditstream/*/package.json; do
    [[ -f "$pkg_json" ]] || continue
    jq -r '"\(.name) \(.version)"' "$pkg_json" >> "$JS_VERSIONS_FILE"
  done
}

# Removes credentials from connection URLs and terminal escape sequences from a log excerpt.
sanitize_log() {
  local esc
  esc="$(printf '\033')"
  sed -E -e "s/${esc}\\[[0-9;]*[A-Za-z]//g" -e 's#(://[^:/@[:space:]]+):[^@[:space:]]*@#\1:***@#g'
}

cell() {
  local pg="$1"
  local step="$2"
  local res status seconds code
  res="$(result_of "$pg" "$step")"
  if [[ -z "$res" ]]; then
    if [[ "$pg" == "$CURRENT_PG" && "$step" == "$CURRENT_STEP" ]]; then
      printf '**stopped**'
    else
      printf 'not run'
    fi
    return 0
  fi
  IFS=$'\t' read -r status seconds code <<<"$res"
  if [[ "$status" == "PASS" ]]; then
    printf 'PASS (%ss)' "$seconds"
  else
    printf '**FAIL** (exit %s, %ss)' "$code" "$seconds"
  fi
}

write_report() {
  local overall="$1"
  local pg json server packages tmp
  tmp="${REPORT}.tmp.$$"
  packages="not installed"
  if [[ -s "$JS_VERSIONS_FILE" ]]; then
    packages="$(sort -u "$JS_VERSIONS_FILE" | awk '{ printf "%s`%s@%s`", (NR > 1 ? ", " : ""), $1, $2 }')"
  fi

  {
    echo "# Release verification report: ${overall}"
    echo ""
    echo "- **Date:** ${STARTED_AT} to $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "- **Command:** \`${INVOCATION}\`"
    echo "- **auditstream-lab:** \`${LAB_REV}\`"
    echo "- **CLI:** \`${CLI_VERSION}\`, ${CLI_SOURCE}"
    echo "- **CLI binary SHA-256:** \`${CLI_SHA256}\`"
    echo "- **@auditstream/\* packages:** ${packages} (${JS_SOURCE})"
    echo "- **PostgreSQL:** ${PG_LIST[*]} (\`postgres:<major>-alpine\`), through PgBouncer 1.26 in transaction mode"
    echo "- **Managed cloud:** skipped (deferred, auditstream/auditstream#222)"
    echo ""
    echo "## PostgreSQL matrix"
    echo ""
    echo "| PostgreSQL | Server | Bootstrap | Smoke | Soak | Upgrade from v0.1.0 |"
    echo "| --- | --- | --- | --- | --- | --- |"
    for pg in "${PG_LIST[@]}"; do
      server="not started"
      if [[ -s "${GAUNTLET_DIR}/server-pg${pg}.txt" ]]; then
        server="$(head -n 1 "${GAUNTLET_DIR}/server-pg${pg}.txt")"
      elif [[ -n "$(result_of "$pg" start)" ]]; then
        server="**failed to start**"
      fi
      echo "| ${pg} | ${server} | $(cell "$pg" bootstrap) | $(cell "$pg" smoke) | $(cell "$pg" soak) | $(cell "$pg" upgrade) |"
    done
    echo ""
    echo "## Soak"
    echo ""
    echo "${SOAK_SECONDS} seconds per PostgreSQL version, HTTP and SQL against both apps with \`auditstream export\` running alongside, then the invariant oracle."
    echo ""
    echo "| PostgreSQL | Result | Requests | Requests/s | Latency p50 / p95 / p99 (ms) | Exported events | Committed mutations | Invariants |"
    echo "| --- | --- | --- | --- | --- | --- | --- | --- |"
    for pg in "${PG_LIST[@]}"; do
      json="${GAUNTLET_DIR}/soak-pg${pg}.json"
      if [[ -s "$json" ]] && jq -e . "$json" >/dev/null 2>&1; then
        jq -r --arg pg "$pg" '
          (.invariants | map(select(.passed)) | length) as $ok
          | "| \($pg) | \(if .passed then "PASS" else "**FAIL**" end) | \(.requests) | \(.rps) | \(.latencyMs.p50) / \(.latencyMs.p95) / \(.latencyMs.p99) | \(.exportedEvents) | \(.committedMutations) | \($ok)/\(.invariants | length)\(
              if $ok < (.invariants | length)
              then " (failed: \(.invariants | map(select(.passed | not) | .name) | join(", ")))"
              else "" end) |"' "$json"
      elif [[ -n "$(result_of "$pg" soak)" ]]; then
        echo "| ${pg} | **FAIL** | no soak report | | | | | |"
      else
        echo "| ${pg} | not run | | | | | | |"
      fi
    done
    echo ""
    echo "## Upgrade from v0.1.0"
    echo ""
    echo "Installs the SQL that the published v0.1.0 CLI generated (\`fixtures/v0.1.0\`), writes history rows, refreshes the installation in place with the candidate (\`auditstream init\` and its migration), writes more rows, and reads every row back with the candidate's \`history\` and \`export\`."
    echo ""
    echo "| PostgreSQL | Result | Rows before | \`verify\` before refresh | Refresh migration | \`verify\` after | \`init\` again | Rows after (expected) | In \`history\` | Exported | Lost |"
    echo "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |"
    for pg in "${PG_LIST[@]}"; do
      json="${GAUNTLET_DIR}/upgrade-pg${pg}.json"
      if [[ -s "$json" ]] && jq -e . "$json" >/dev/null 2>&1; then
        jq -r --arg pg "$pg" '
          def v: if . == "" then "-" else . end;
          "| \($pg) | \(if .result == "PASS" then "PASS" else "**FAIL**: \(.failure | gsub("\\|"; "\\|") | gsub("\n"; " ") | .[0:300])" end) | \(.rows_before | v) | \(.verify_before | v) | \(.refresh_migration | v) | \(.verify_after | v) | \(.reinit | v) | \(.rows_after | v) (\(.expected_after | v)) | \(.history_rows | v) | \(.exported_rows | v) | \(.lost_rows | v) |"' "$json"
      elif [[ -n "$(result_of "$pg" upgrade)" ]]; then
        echo "| ${pg} | **FAIL** | no summary | | | | | | | | |"
      else
        echo "| ${pg} | not run | | | | | | | | | |"
      fi
    done

    if [[ -n "$FAILED_STEP" ]]; then
      echo ""
      echo "## Failure"
      echo ""
      echo "**${FAILED_STEP}** exited with status ${FAILED_STATUS}. The steps after it did not run. Last lines of its log:"
      echo ""
      echo "~~~text"
      if [[ -f "$FAILED_LOG" ]]; then
        tail -n 40 "$FAILED_LOG" | sanitize_log
      fi
      echo "~~~"
    elif [[ "$overall" != "PASS" ]]; then
      echo ""
      echo "## Failure"
      echo ""
      if [[ -n "$CURRENT_STEP" ]]; then
        echo "The gauntlet stopped (${overall}) during **PostgreSQL ${CURRENT_PG}: ${CURRENT_STEP}**. See its console output and \`.tmp/gauntlet/logs/\`."
      else
        echo "The gauntlet stopped (${overall}) before it finished. See its console output."
      fi
    fi

    for pg in "${PG_LIST[@]}"; do
      if [[ -s "${GAUNTLET_DIR}/soak-pg${pg}.md" ]]; then
        echo ""
        echo "<details><summary>Soak invariants on PostgreSQL ${pg}</summary>"
        echo ""
        tail -n +2 "${GAUNTLET_DIR}/soak-pg${pg}.md"
        echo ""
        echo "</details>"
      fi
    done
  } > "$tmp"
  mv -f "$tmp" "$REPORT"
}

finish() {
  local exit_code=$?
  trap - EXIT
  if [[ "$STACK_UP" -eq 1 && -n "$CURRENT_PG" ]]; then
    echo ""
    echo "=== PostgreSQL ${CURRENT_PG}: teardown ==="
    compose_down "$CURRENT_PG" || exit_code=1
  fi
  local overall="PASS"
  if [[ "$exit_code" -eq 130 || "$exit_code" -eq 143 ]]; then
    overall="INTERRUPTED"
  elif [[ "$exit_code" -ne 0 ]]; then
    overall="FAIL"
  fi
  if [[ -d "$GAUNTLET_DIR" ]]; then
    mkdir -p "$(dirname "$REPORT")"
    if write_report "$overall"; then
      echo ""
      echo "Report (${overall}): ${REPORT}"
    else
      echo "ERROR: could not write the report to ${REPORT}" >&2
      [[ "$exit_code" -ne 0 ]] || exit_code=1
    fi
  fi
  exit "$exit_code"
}

rm -rf "$GAUNTLET_DIR"
mkdir -p "$LOG_DIR"
: > "$RESULTS_FILE"
: > "$JS_VERSIONS_FILE"

trap 'exit 130' INT
trap 'exit 143' TERM
trap finish EXIT

# Remove a stack that an interrupted gauntlet run left behind, then check that the ports are free.
docker compose down -v --remove-orphans >/dev/null 2>&1 || true
ensure_port_free "PostgreSQL (PG_PORT)" "$PG_PORT"
ensure_port_free "PgBouncer (PGBOUNCER_PORT)" "$PGBOUNCER_PORT"

if command -v git >/dev/null 2>&1 && LAB_REV="$(git -C "$LAB_ROOT" rev-parse HEAD 2>/dev/null)"; then
  if [[ -n "$(git -C "$LAB_ROOT" status --porcelain 2>/dev/null)" ]]; then
    LAB_REV+=" (with uncommitted changes)"
  fi
else
  LAB_REV="unknown"
fi

echo "==> Resolving the auditstream CLI..."
if [[ -n "${AUDITSTREAM_BIN:-}" ]]; then
  CLI_SOURCE="local binary"
elif [[ -n "${AUDITSTREAM_VERSION:-}" ]]; then
  CLI_SOURCE="GitHub Release \`auditstream-v${AUDITSTREAM_VERSION}\` (archive SHA-256 checked)"
else
  CLI_SOURCE="latest GitHub Release (archive SHA-256 checked)"
  # A cached "latest" may be an older release.
  export AUDITSTREAM_FORCE_DOWNLOAD=1
fi
CLI_BIN="$(resolve_auditstream_bin)"
unset AUDITSTREAM_FORCE_DOWNLOAD
if [[ "$CLI_SOURCE" == "local binary" ]]; then
  CLI_SOURCE="local binary \`${CLI_BIN}\`"
  if [[ -n "${GAUNTLET_CLI_SOURCE:-}" ]]; then
    CLI_SOURCE+=", $(printf '%s' "$GAUNTLET_CLI_SOURCE" | head -n 1 | tr -d '`|')"
  fi
fi
CLI_VERSION="$("$CLI_BIN" --version)"
CLI_SHA256="$(compute_sha256_hex "$CLI_BIN")"
# Every step uses this exact binary.
export AUDITSTREAM_BIN="$CLI_BIN"
echo "  - ${CLI_VERSION} (${CLI_BIN})"

if [[ -n "$JS_VERSION" ]]; then
  tgz_dir="${GAUNTLET_DIR}/js-${JS_VERSION}"
  mkdir -p "$tgz_dir"
  echo "==> Packing @auditstream/{node,drizzle,prisma}@${JS_VERSION} from ${NPM_REGISTRY}..."
  (
    cd "$tgz_dir"
    npm pack --loglevel warn --ignore-scripts --registry "$NPM_REGISTRY" \
      "@auditstream/node@${JS_VERSION}" \
      "@auditstream/drizzle@${JS_VERSION}" \
      "@auditstream/prisma@${JS_VERSION}"
  )
  export AUDITSTREAM_JS_TGZ_DIR="$tgz_dir"
  JS_SOURCE="npm ${JS_VERSION} from ${NPM_REGISTRY}"
elif [[ -n "${AUDITSTREAM_JS_TGZ_DIR:-}" ]]; then
  JS_SOURCE="local tarballs in \`${AUDITSTREAM_JS_TGZ_DIR}\`"
fi

for pg in "${PG_LIST[@]}"; do
  export PG_VERSION="$pg"
  CURRENT_PG="$pg"
  STACK_UP=1
  run_step "$pg" start compose_up
  run_step "$pg" bootstrap "${LAB_ROOT}/scripts/bootstrap.sh"
  record_js_versions
  run_step "$pg" smoke "${LAB_ROOT}/scripts/smoke-interactive.sh"
  run_step "$pg" soak "${LAB_ROOT}/soak/run.sh" \
    --duration "$SOAK_SECONDS" \
    --out "${GAUNTLET_DIR}/soak-pg${pg}.md" \
    --json-out "${GAUNTLET_DIR}/soak-pg${pg}.json"
  run_step "$pg" upgrade "${LAB_ROOT}/scripts/upgrade-check.sh" \
    --summary "${GAUNTLET_DIR}/upgrade-pg${pg}.json"
  echo ""
  echo "=== PostgreSQL ${pg}: teardown ==="
  if ! compose_down "$pg"; then
    FAILED_STEP="PostgreSQL ${pg}: teardown"
    FAILED_LOG="${LOG_DIR}/pg${pg}-teardown.log"
    FAILED_STATUS=1
    exit 1
  fi
  CURRENT_PG=""
done

echo ""
echo "PASS: every step passed on PostgreSQL ${PG_LIST[*]}"
