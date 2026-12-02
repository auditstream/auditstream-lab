#!/usr/bin/env bash
# Upgrade check, v0.1.0 to the candidate CLI, against the lab's PostgreSQL (direct connection):
#   - installs the SQL that the published v0.1.0 CLI generated (fixtures/v0.1.0) in a fresh
#     lab_upgrade database, with the grants a v0.1.0 installation needed by hand
#   - writes history rows as app_user: INSERT, UPDATE and DELETE with actors in SQL comments,
#     set_config and log_event
#   - runs the candidate `verify`, then refreshes the installation in place as the candidate
#     directs: `auditstream init` in the project the v0.1.0 CLI wrote, and the migration it writes
#   - asserts a clean `verify`, an `init` that is then up to date, and, after more writes, that
#     `history` and `export` return every row written before and after the upgrade

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

SUMMARY_OUT=""

usage() {
  cat <<'EOUSAGE'
Usage: ./scripts/upgrade-check.sh [--summary <path>]

Options:
  --summary <path>  Write a JSON summary of the check to this path (also when it fails)
  -h, --help        Show this help message
EOUSAGE
}

while [[ "$#" -gt 0 ]]; do
  case "$1" in
    --summary)
      if [[ "$#" -lt 2 || -z "${2:-}" ]]; then
        echo "ERROR: --summary requires a non-empty value" >&2
        exit 2
      fi
      SUMMARY_OUT="$2"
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

# shellcheck source=scripts/common.sh
source "${SCRIPT_DIR}/common.sh"

require_cmd psql
require_cmd jq

FIXTURE_DIR="${LAB_ROOT}/fixtures/v0.1.0"
WORK_DIR="${LAB_ROOT}/.tmp/upgrade"
UPGRADE_DB="lab_upgrade"
SERVER_URL="postgresql://postgres:${PG_ADMIN_PW_ENC}@127.0.0.1:${PG_PORT}/postgres"
ADMIN_URL="postgresql://postgres:${PG_ADMIN_PW_ENC}@127.0.0.1:${PG_PORT}/${UPGRADE_DB}"
APP_URL="postgresql://app_user:${APP_USER_PW_ENC}@127.0.0.1:${PG_PORT}/${UPGRADE_DB}"

# Summary fields, written as JSON on exit so a failed check still reports how far it got.
FAILURE=""
FIXTURE_NAME=""
ROWS_BEFORE=""
VERIFY_BEFORE=""
REFRESH_MIGRATION=""
VERIFY_AFTER=""
REINIT=""
ROWS_AFTER=""
EXPECTED_AFTER=""
HISTORY_ROWS=""
EXPORTED_ROWS=""
LOST_ROWS=""

write_summary() {
  local exit_code=$?
  if [[ -n "$SUMMARY_OUT" ]]; then
    if [[ "$exit_code" -ne 0 && -z "$FAILURE" ]]; then
      FAILURE="exited with status ${exit_code}"
    fi
    mkdir -p "$(dirname "$SUMMARY_OUT")"
    jq -n \
      --arg result "$([[ "$exit_code" -eq 0 ]] && echo PASS || echo FAIL)" \
      --arg failure "$FAILURE" \
      --arg fixture "$FIXTURE_NAME" \
      --arg rows_before "$ROWS_BEFORE" \
      --arg verify_before "$VERIFY_BEFORE" \
      --arg refresh_migration "$REFRESH_MIGRATION" \
      --arg verify_after "$VERIFY_AFTER" \
      --arg reinit "$REINIT" \
      --arg rows_after "$ROWS_AFTER" \
      --arg expected_after "$EXPECTED_AFTER" \
      --arg history_rows "$HISTORY_ROWS" \
      --arg exported_rows "$EXPORTED_ROWS" \
      --arg lost_rows "$LOST_ROWS" \
      '{result: $result, failure: $failure, fixture: $fixture, rows_before: $rows_before,
        verify_before: $verify_before, refresh_migration: $refresh_migration,
        verify_after: $verify_after, reinit: $reinit, rows_after: $rows_after,
        expected_after: $expected_after, history_rows: $history_rows,
        exported_rows: $exported_rows, lost_rows: $lost_rows}' \
      > "$SUMMARY_OUT" || true
  fi
}

trap 'exit 130' INT
trap 'exit 143' TERM
trap write_summary EXIT

fail() {
  FAILURE="$*"
  echo "FAIL: $*" >&2
  exit 1
}

assert_eq() {
  local actual="$1"
  local expected="$2"
  local label="$3"
  if [[ "$actual" != "$expected" ]]; then
    fail "${label}: expected '${expected}', got '${actual}'"
  fi
}

# Trailing SQL comment carrying the actor: compact JSON as unpadded base64url.
actor_comment() {
  local b64
  b64="$(jq -rn --arg actor "$1" '$actor | @base64' | tr '+/' '-_' | tr -d '=')"
  printf "/*auditstream='%s'*/" "$b64"
}

admin_sql() {
  psql -X "$ADMIN_URL" -v ON_ERROR_STOP=1 -qAt -c "$1"
}

app_sql() {
  psql -X "$APP_URL" -v ON_ERROR_STOP=1 -qAt -c "$1"
}

run_cli() {
  (
    cd "$WORK_DIR"
    "$CLI_BIN" --database-url "$ADMIN_URL" "$@"
  )
}

history_count() {
  admin_sql "SELECT count(*) FROM auditstream.changes"
}

# Number of non-empty lines in a file, or in stdin with "-".
count_lines() {
  local n
  n="$(grep -c . "$1" || true)"
  printf '%s' "${n:-0}"
}

ALICE='{"type":"user","id":"alice","tenant":"acme","context":{"requestId":"req-upgrade-1"}}'
BOB='{"type":"user","id":"bob","tenant":"acme"}'
DAVE='{"type":"user","id":"dave","tenant":"acme"}'
AGENT='{"type":"ai_agent","id":"bot_billing","tenant":"acme","onBehalfOf":{"type":"user","id":"alice"}}'
SERVICE='{"type":"service","id":"billing-sync"}'

CLI_BIN="$(resolve_auditstream_bin)"
shopt -s nullglob
fixture_files=("${FIXTURE_DIR}"/migrations/*_auditstream.sql)
shopt -u nullglob
if [[ "${#fixture_files[@]}" -ne 1 ]]; then
  fail "expected exactly 1 v0.1.0 migration in ${FIXTURE_DIR}/migrations, found ${#fixture_files[@]}"
fi
FIXTURE_NAME="$(basename "${fixture_files[0]}")"

wait_for_sql "PostgreSQL (postgres)" "$SERVER_URL"
echo "==> Upgrade check: v0.1.0 to $("$CLI_BIN" --version) on PostgreSQL $(psql -X "$SERVER_URL" -Atc 'SHOW server_version')"

echo "==> Creating a fresh ${UPGRADE_DB} database..."
psql -X "$SERVER_URL" -v ON_ERROR_STOP=1 -q <<EOSQL
DROP DATABASE IF EXISTS ${UPGRADE_DB} WITH (FORCE);
CREATE DATABASE ${UPGRADE_DB};
GRANT CONNECT ON DATABASE ${UPGRADE_DB} TO app_user;
EOSQL

# The project the v0.1.0 CLI wrote: its auditstream.toml and migration, copied so the candidate's
# migration lands in .tmp and the tracked fixture stays unchanged.
rm -rf "$WORK_DIR"
mkdir -p "${WORK_DIR}/migrations"
cp "${FIXTURE_DIR}/auditstream.toml" "${WORK_DIR}/auditstream.toml"
cp "${fixture_files[0]}" "${WORK_DIR}/migrations/${FIXTURE_NAME}"

echo "==> Installing v0.1.0 (fixtures/v0.1.0/migrations/${FIXTURE_NAME})..."
psql -X "$ADMIN_URL" -v ON_ERROR_STOP=1 -q -f "${FIXTURE_DIR}/schema.sql"
psql -X "$ADMIN_URL" -v ON_ERROR_STOP=1 -q -f "${WORK_DIR}/migrations/${FIXTURE_NAME}"
# v0.1.0 granted nothing to application roles; its users granted app_user by hand.
psql -X "$ADMIN_URL" -v ON_ERROR_STOP=1 -q <<'EOSQL'
GRANT USAGE ON SCHEMA public TO app_user;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.invoice, public.line_item TO app_user;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO app_user;
GRANT USAGE ON SCHEMA auditstream TO app_user;
GRANT SELECT ON auditstream.changes TO app_user;
GRANT EXECUTE ON FUNCTION auditstream.log_event(text, jsonb, jsonb) TO app_user;
EOSQL

echo "==> Writing history rows with v0.1.0 as app_user..."
inv1="$(app_sql "INSERT INTO public.invoice (status, total, password_hash) VALUES ('draft', 100.00, 'secret-v010') RETURNING id $(actor_comment "$ALICE")")"
[[ "$inv1" =~ ^[0-9]+$ ]] || fail "invalid invoice id '${inv1}'"
app_sql "INSERT INTO public.line_item (invoice_id, description, amount) VALUES (${inv1}, 'Setup', 40.00), (${inv1}, 'Support', 60.00) $(actor_comment "$ALICE")"
app_sql "UPDATE public.invoice SET status = 'sent' WHERE id = ${inv1} $(actor_comment "$AGENT")"
app_sql "DELETE FROM public.line_item WHERE invoice_id = ${inv1} AND description = 'Support' $(actor_comment "$BOB")"
app_sql "SELECT auditstream.log_event('invoice.sent', jsonb_build_object('id', ${inv1}), '{\"channel\":\"email\"}'::jsonb) $(actor_comment "$ALICE")" >/dev/null
app_sql "BEGIN; SELECT set_config('auditstream.actor', '${SERVICE}', true); UPDATE public.invoice SET total = 90.00 WHERE id = ${inv1}; COMMIT;" >/dev/null

ROWS_BEFORE="$(history_count)"
assert_eq "$ROWS_BEFORE" "7" "v0.1.0 history rows"
unattributed="$(admin_sql "SELECT count(*) FROM auditstream.changes WHERE actor IS NULL OR actor_source NOT IN ('comment', 'set_config')")"
assert_eq "$unattributed" "0" "v0.1.0 rows without a resolved actor"
admin_sql "SELECT event_id FROM auditstream.changes ORDER BY id" > "${WORK_DIR}/before.ids"
echo "  - ${ROWS_BEFORE} rows recorded by v0.1.0"

echo "==> Running the candidate verify before the refresh..."
verify_before_json="$(run_cli verify --format json 2>/dev/null || true)"
if findings="$(jq -er '.findings | length' <<<"$verify_before_json" 2>/dev/null)"; then
  VERIFY_BEFORE="${findings} findings"
else
  VERIFY_BEFORE="no JSON report"
fi
echo "  - ${VERIFY_BEFORE} (an installation of v0.1.0 needs the refresh)"

echo "==> Refreshing in place: candidate init and its migration..."
init_out="$(run_cli init --app-role app_user)" || fail "candidate init exited non-zero"
refresh_files=()
while IFS= read -r line; do
  [[ -n "$line" ]] && refresh_files+=("$line")
done <<<"$init_out"
if [[ "${#refresh_files[@]}" -eq 0 ]]; then
  REFRESH_MIGRATION="none (up to date)"
else
  REFRESH_MIGRATION=""
  for file in "${refresh_files[@]}"; do
    [[ "$file" == /* ]] || file="${WORK_DIR}/${file}"
    [[ -f "$file" ]] || fail "candidate init printed '${file}', which is not a file"
    echo "  - applying $(basename "$file")"
    psql -X "$ADMIN_URL" -v ON_ERROR_STOP=1 -q -f "$file"
    REFRESH_MIGRATION+="${REFRESH_MIGRATION:+, }$(basename "$file")"
  done
fi

echo "==> Running the candidate verify after the refresh..."
verify_status=0
verify_after_json="$(run_cli verify --format json)" || verify_status=$?
if [[ "$verify_status" -ne 0 ]] || ! jq -e '.ok == true and (.findings | length == 0)' <<<"$verify_after_json" >/dev/null 2>&1; then
  printf '%s\n' "$verify_after_json" >&2
  VERIFY_AFTER="$(jq -r '"\(.findings | length) findings"' <<<"$verify_after_json" 2>/dev/null || echo "no JSON report")"
  kinds="$(jq -r '[.findings[] | "\(.kind) \(.object)"] | .[0:4] | join("; ")' <<<"$verify_after_json" 2>/dev/null || true)"
  fail "candidate verify after the refresh is not clean (exit ${verify_status}, ${VERIFY_AFTER}${kinds:+: ${kinds}})"
fi
VERIFY_AFTER="clean"

init_again_out="$(run_cli init --app-role app_user 2>&1)" || fail "candidate init re-run exited non-zero"
migration_count="$(find "${WORK_DIR}/migrations" -type f -name '*_auditstream.sql' | wc -l | tr -d '[:space:]')"
assert_eq "$migration_count" "$((1 + ${#refresh_files[@]}))" "migrations after re-running init"
[[ "$init_again_out" == *"up to date"* ]] || fail "candidate init re-run did not report 'up to date': ${init_again_out}"
REINIT="up to date"

echo "==> Writing history rows with the candidate's SQL as app_user..."
inv2="$(app_sql "INSERT INTO public.invoice (status, total, password_hash) VALUES ('draft', 25.00, 'secret-v02') RETURNING id $(actor_comment "$DAVE")")"
[[ "$inv2" =~ ^[0-9]+$ ]] || fail "invalid invoice id '${inv2}'"
app_sql "UPDATE public.invoice SET status = 'paid' WHERE id = ${inv1} $(actor_comment "$AGENT")"
# Excluded-only change: no history row.
app_sql "UPDATE public.invoice SET password_hash = 'secret-rotated' WHERE id = ${inv1} $(actor_comment "$ALICE")"
app_sql "DELETE FROM public.line_item WHERE invoice_id = ${inv1} $(actor_comment "$ALICE")"
app_sql "SELECT auditstream.log_event('invoice.paid', jsonb_build_object('id', ${inv1}), '{\"method\":\"card\"}'::jsonb) $(actor_comment "$ALICE")" >/dev/null
app_sql "BEGIN; SELECT set_config('auditstream.actor', '${SERVICE}', true); UPDATE public.invoice SET total = 30.00 WHERE id = ${inv2}; COMMIT;" >/dev/null
app_sql "DELETE FROM public.invoice WHERE id = ${inv2} $(actor_comment "$DAVE")"

EXPECTED_AFTER="$((ROWS_BEFORE + 6))"
ROWS_AFTER="$(history_count)"
admin_sql "SELECT event_id FROM auditstream.changes ORDER BY id" > "${WORK_DIR}/after.ids"
unattributed="$(admin_sql "SELECT count(*) FROM auditstream.changes WHERE actor IS NULL OR actor_source NOT IN ('comment', 'set_config')")"
assert_eq "$unattributed" "0" "history rows without a resolved actor"

echo "==> Reading every row back with the candidate history and export..."
history_jsonl="$(run_cli history --format json --limit 1000 --quiet)"
jq -r '.event_id' <<<"$history_jsonl" | sort -u > "${WORK_DIR}/history.ids"
HISTORY_ROWS="$(count_lines "${WORK_DIR}/history.ids")"

export_jsonl="$(run_cli export --format jsonl --quiet)"
jq -r '.event_id' <<<"$export_jsonl" > "${WORK_DIR}/export.all.ids"
sort -u "${WORK_DIR}/export.all.ids" > "${WORK_DIR}/export.ids"
EXPORTED_ROWS="$(count_lines "${WORK_DIR}/export.all.ids")"

# A row is kept when it is in the history table, in `history` and in `export`. Lost rows are the
# rows written before the upgrade that are not kept, plus the rows written after it that are not.
sort -u "${WORK_DIR}/before.ids" > "${WORK_DIR}/before.sorted.ids"
sort -u "${WORK_DIR}/after.ids" \
  | comm -12 - "${WORK_DIR}/history.ids" \
  | comm -12 - "${WORK_DIR}/export.ids" > "${WORK_DIR}/kept.ids"
lost_before="$(comm -23 "${WORK_DIR}/before.sorted.ids" "${WORK_DIR}/kept.ids" | count_lines -)"
kept_after="$(comm -13 "${WORK_DIR}/before.sorted.ids" "${WORK_DIR}/kept.ids" | count_lines -)"
written_after="$((EXPECTED_AFTER - ROWS_BEFORE))"
lost_after="$((kept_after < written_after ? written_after - kept_after : 0))"
LOST_ROWS="$((lost_before + lost_after))"
echo "  - table ${ROWS_AFTER}, history ${HISTORY_ROWS}, export ${EXPORTED_ROWS}; lost: ${lost_before} written before, ${lost_after} written after"

assert_eq "$LOST_ROWS" "0" "lost rows"
assert_eq "$ROWS_AFTER" "$EXPECTED_AFTER" "history rows after the upgrade"
assert_eq "$HISTORY_ROWS" "$EXPECTED_AFTER" "rows in the candidate history"
assert_eq "$EXPORTED_ROWS" "$EXPECTED_AFTER" "rows in the candidate export"
assert_eq "$(count_lines "${WORK_DIR}/export.ids")" "$EXPORTED_ROWS" "distinct event_id values in the export"

if [[ "$export_jsonl" == *"secret-"* || "$history_jsonl" == *"secret-"* ]]; then
  fail "an excluded password_hash value reached history or export"
fi

invoice_history="$(run_cli history --table public.invoice --record-id "$inv1" --format json --quiet)"
jq -se '
  (map(select(.op == "UPDATE")) | length) == 3 and
  any(.[]; .op == "INSERT" and .actor.id == "alice" and .actor_source == "comment" and .context.requestId == "req-upgrade-1") and
  any(.[]; .op == "UPDATE" and .after.status == "sent" and .actor.type == "ai_agent" and .actor.onBehalfOf.id == "alice") and
  any(.[]; .op == "UPDATE" and .after.total == 90.00 and .actor.id == "billing-sync" and .actor_source == "set_config") and
  any(.[]; .op == "UPDATE" and .after.status == "paid" and .actor.type == "ai_agent" and .actor_source == "comment")
' <<<"$invoice_history" >/dev/null || fail "candidate history of invoice ${inv1} does not span the upgrade: ${invoice_history}"

echo ""
echo "PASS: v0.1.0 to candidate upgrade kept all ${EXPECTED_AFTER} history rows (${ROWS_BEFORE} before, $((EXPECTED_AFTER - ROWS_BEFORE)) after) with a clean verify"
