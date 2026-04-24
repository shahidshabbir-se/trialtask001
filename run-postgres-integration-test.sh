#!/usr/bin/env bash

set -euo pipefail

ROOT_DIR="$(dirname "$0")"
DB_HOST="127.0.0.1"
DB_PORT="54329"
DB_USER="postgres"
DB_PASSWORD="postgres"
DB_NAME="dispatch_test"
MIGRATION_FILE="$ROOT_DIR/dispatch/migrations/001_initial_schema.up.sql"

export PGPASSWORD="$DB_PASSWORD"

psql_scalar() {
  psql -X -q -t -A -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d "$1" -c "$2"
}

psql_csv() {
  psql -X -q -t -A -F ',' -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d "$1" -c "$2"
}

cleanup() {
  docker compose down -v >/dev/null 2>&1 || true
}

trap cleanup EXIT

docker compose up -d postgres >/dev/null

until psql -X -q -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d postgres -c "SELECT 1" >/dev/null 2>&1; do
  sleep 1
done

psql -X -q -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d postgres -v ON_ERROR_STOP=1 -c "DROP DATABASE IF EXISTS $DB_NAME;"
psql -X -q -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d postgres -v ON_ERROR_STOP=1 -c "CREATE DATABASE $DB_NAME;"
psql -X -q -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d "$DB_NAME" -v ON_ERROR_STOP=1 -f "$MIGRATION_FILE" >/dev/null

run1_id="$(psql_scalar "$DB_NAME" "INSERT INTO delivery_runs DEFAULT VALUES RETURNING id")"
run2_id="$(psql_scalar "$DB_NAME" "INSERT INTO delivery_runs DEFAULT VALUES RETURNING id")"
order1_id="$(psql_scalar "$DB_NAME" "INSERT INTO orders DEFAULT VALUES RETURNING id")"
order2_id="$(psql_scalar "$DB_NAME" "INSERT INTO orders DEFAULT VALUES RETURNING id")"
order3_id="$(psql_scalar "$DB_NAME" "INSERT INTO orders DEFAULT VALUES RETURNING id")"
order4_id="$(psql_scalar "$DB_NAME" "INSERT INTO orders DEFAULT VALUES RETURNING id")"

assignment1="$(psql_csv "$DB_NAME" "SELECT order_id,delivery_run_id,stop_id,sequence,order_status,idempotency_replayed FROM assign_order_to_delivery_run('$order1_id'::uuid, '$run1_id'::uuid, NULL)")"
if [[ "$assignment1" != "$order1_id,$run1_id,"*",1,assigned,f" ]]; then
  printf 'Unexpected first assignment result: %s\n' "$assignment1"
  exit 1
fi

set +e
duplicate_output="$(psql -X -q -t -A -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d "$DB_NAME" -v ON_ERROR_STOP=1 -c "SELECT * FROM assign_order_to_delivery_run('$order1_id'::uuid, '$run2_id'::uuid, NULL)" 2>&1)"
duplicate_status=$?
set -e
if [[ $duplicate_status -eq 0 ]]; then
  printf 'Duplicate assignment unexpectedly succeeded\n'
  exit 1
fi
if [[ "$duplicate_output" != *"order already assigned"* ]]; then
  printf 'Unexpected duplicate assignment error: %s\n' "$duplicate_output"
  exit 1
fi

idempotent_first="$(psql_csv "$DB_NAME" "SELECT order_id,delivery_run_id,stop_id,sequence,order_status,idempotency_replayed FROM assign_order_to_delivery_run('$order2_id'::uuid, '$run1_id'::uuid, 'assign-order-1')")"
idempotent_second="$(psql_csv "$DB_NAME" "SELECT order_id,delivery_run_id,stop_id,sequence,order_status,idempotency_replayed FROM assign_order_to_delivery_run('$order2_id'::uuid, '$run1_id'::uuid, 'assign-order-1')")"
first_without_replay="${idempotent_first%,f}"
second_without_replay="${idempotent_second%,t}"
if [[ "$first_without_replay" != "$second_without_replay" ]]; then
  printf 'Idempotent retry returned a different logical result\n'
  exit 1
fi
if [[ "$idempotent_second" != *",t" ]]; then
  printf 'Expected idempotent replay flag on retry, got: %s\n' "$idempotent_second"
  exit 1
fi

tmp1="$(mktemp)"
tmp2="$(mktemp)"
psql -X -q -t -A -F ',' -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d "$DB_NAME" -c "SELECT order_id,delivery_run_id,stop_id,sequence,order_status,idempotency_replayed FROM assign_order_to_delivery_run('$order3_id'::uuid, '$run2_id'::uuid, NULL)" >"$tmp1" &
pid1=$!
psql -X -q -t -A -F ',' -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d "$DB_NAME" -c "SELECT order_id,delivery_run_id,stop_id,sequence,order_status,idempotency_replayed FROM assign_order_to_delivery_run('$order4_id'::uuid, '$run2_id'::uuid, NULL)" >"$tmp2" &
pid2=$!
wait "$pid1"
wait "$pid2"
concurrent_results="$(psql_csv "$DB_NAME" "SELECT sequence, order_id FROM stops WHERE delivery_run_id = '$run2_id'::uuid ORDER BY sequence")"
rm -f "$tmp1" "$tmp2"
expected_concurrent=$'1,'"$order3_id"$'\n2,'"$order4_id"
alternate_concurrent=$'1,'"$order4_id"$'\n2,'"$order3_id"
if [[ "$concurrent_results" != "$expected_concurrent" && "$concurrent_results" != "$alternate_concurrent" ]]; then
  printf 'Concurrent assignment produced unexpected sequences:\n%s\n' "$concurrent_results"
  exit 1
fi

stop1_id="$(psql_scalar "$DB_NAME" "SELECT stop_id FROM assign_order_to_delivery_run('$order2_id'::uuid, '$run1_id'::uuid, 'assign-order-1')")"
completion_first="$(psql_csv "$DB_NAME" "SELECT stop_id,order_id,order_status,idempotency_replayed FROM complete_stop('$stop1_id'::uuid, 'complete-stop-1')")"
completion_second="$(psql_csv "$DB_NAME" "SELECT stop_id,order_id,order_status,idempotency_replayed FROM complete_stop('$stop1_id'::uuid, 'complete-stop-1')")"
if [[ "$completion_first" != "$stop1_id,$order2_id,completed,f" ]]; then
  printf 'Unexpected completion result: %s\n' "$completion_first"
  exit 1
fi
if [[ "$completion_second" != "$stop1_id,$order2_id,completed,t" ]]; then
  printf 'Unexpected completion replay result: %s\n' "$completion_second"
  exit 1
fi

printf 'Postgres integration test passed.\n'
