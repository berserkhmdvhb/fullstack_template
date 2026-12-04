#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# db-credentials.bats — the snippet the backup and restore-check CronJobs source
# (charts/<chart>/files/db-credentials.sh): user and database from files, a libpq password file
# with the password's `\` and `:` escaped, mode 0600. Run by busybox-compatible POSIX sh (dash here).
# -----------------------------------------------------------------------------

setup() {
  SNIPPET="$(dirname "$BATS_TEST_DIRNAME")/../charts/your-service-name/files/db-credentials.sh"
  D="$BATS_TEST_TMPDIR"
  printf '%s' 'app_user' > "$D/username"
  printf '%s' 'app_db' > "$D/database"
  printf '%s' 'p:a\ss:w\\rd' > "$D/password"
  export DB_USER_FILE="$D/username" DB_NAME_FILE="$D/database" DB_PASSWORD_FILE="$D/password"
  export PGPASSFILE="$D/pgpass"
}

@test "user and database come from their files, and are exported" {
  run sh -c '. "$1" && env | grep -E "^(DB_USER|DB_NAME)="' _ "$SNIPPET"
  [ "$status" -eq 0 ]
  [[ "$output" == *"DB_USER=app_user"* ]]
  [[ "$output" == *"DB_NAME=app_db"* ]]
}

@test "the password file holds the escaped password and is mode 0600" {
  run sh -c '. "$1"' _ "$SNIPPET"
  [ "$status" -eq 0 ]
  [ "$(cat "$PGPASSFILE")" = '*:*:*:*:p\:a\\ss\:w\\\\rd' ]
  [ "$(stat -c %a "$PGPASSFILE")" = "600" ]
}

@test "the password is not in the environment" {
  run sh -c '. "$1" && env' _ "$SNIPPET"
  [ "$status" -eq 0 ]
  [[ "$output" != *"p:a"* ]]
  [[ "$output" == *"PGPASSFILE=$PGPASSFILE"* ]]
}

@test "a looser umask still gives mode 0600" {
  run sh -c 'umask 000; . "$1"' _ "$SNIPPET"
  [ "$status" -eq 0 ]
  [ "$(stat -c %a "$PGPASSFILE")" = "600" ]
}

@test "a missing *_FILE variable stops with its name" {
  unset DB_PASSWORD_FILE
  run sh -c '. "$1"' _ "$SNIPPET"
  [ "$status" -ne 0 ]
  [[ "$output" == *"DB_PASSWORD_FILE is required"* ]]
}
