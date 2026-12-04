# shellcheck shell=sh
# -----------------------------------------------------------------------------
# db-credentials.sh — sourced (`. file`) by the backup and the restore-check CronJobs (mounted from
# the <fullname>-pg-client-lib ConfigMap), POSIX sh for the client image's busybox.
# Reads the database's credentials from the mounted Secret files and sets, for libpq and the script:
#   DB_USER, DB_NAME  from the files named by DB_USER_FILE and DB_NAME_FILE;
#   PGPASSFILE        a password file written under umask 077 (default /tmp/.pgpass), from the file
#                     named by DB_PASSWORD_FILE. The password never goes through argv or the environment.
# Why a file of our own: a Secret volume is group-readable (fsGroup), and libpq ignores a password
# file with group or world access. In the entry, `\` and `:` are escaped.
# -----------------------------------------------------------------------------
: "${DB_USER_FILE:?DB_USER_FILE is required}"
: "${DB_NAME_FILE:?DB_NAME_FILE is required}"
: "${DB_PASSWORD_FILE:?DB_PASSWORD_FILE is required}"
DB_USER=$(cat "$DB_USER_FILE")
DB_NAME=$(cat "$DB_NAME_FILE")
PGPASSFILE="${PGPASSFILE:-/tmp/.pgpass}"
(umask 077 && { printf '*:*:*:*:'; sed 's/[\\:]/\\&/g' "$DB_PASSWORD_FILE"; } > "$PGPASSFILE")
export DB_USER DB_NAME PGPASSFILE
