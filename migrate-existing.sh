#!/usr/bin/env bash
#
# migrate-existing.sh - migrate an existing split monit-brevo / authwatch /
# uu-brevo-notify installation to the shared brevo-alert delivery command.
#
# Usage:
#   sudo /path/to/brevo-alert/migrate-existing.sh [--dry-run] [--send-test]
#
# Options:
#   --dry-run            show the plan; read credentials but change nothing
#   --send-test          send one real test email through brevo-alert at the end
#   --monit-dir PATH     monit-brevo checkout (default: ../monit-brevo)
#   --authwatch-dir PATH authwatch checkout (default: ../authwatch)
#   --uu-dir PATH        uu-brevo-notify checkout (default: ../uu-brevo-notify)
#
# The script must be run as root because it reads and rewrites root-only
# configuration. It backs up existing configs under /root first, creates
# /etc/brevo-alert/brevo.env from the existing credentials, installs the
# shared command and updated consumers, strips credentials from the component
# configs, removes the obsolete Monit reboot check, and finally removes
# /etc/monit/brevo.env. No secret values are printed. Safe to re-run.

set -euo pipefail
umask 077
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SHARED_DIR="$SCRIPT_DIR"
MONIT_DIR="$SCRIPT_DIR/../monit-brevo"
AUTHWATCH_DIR="$SCRIPT_DIR/../authwatch"
UU_DIR="$SCRIPT_DIR/../uu-brevo-notify"

readonly TARGET_SHARED_CONFIG=/etc/brevo-alert/brevo.env
readonly MONIT_ENV=/etc/monit/brevo.env
readonly AUTHWATCH_CONF=/etc/authwatch.conf
readonly UU_CONF=/etc/uu-brevo-notify.conf

DRY_RUN=0
SEND_TEST=0
BACKUP_DIR=""
TMP_DIR=""
NEED_SHARED_WRITE=0
SOURCE_DESC=""
API_KEY=""
SENDER=""
SENDER_NAME=""
RECIPIENT=""

CRED_RE='^[[:space:]]*((export|readonly)[[:space:]]+)?(BREVO_API_KEY|SENDER_EMAIL|SENDER_NAME|RECIPIENT_EMAIL|BREVO_SENDER_EMAIL|BREVO_SENDER_NAME|ALERT_RECIPIENT_EMAIL)[[:space:]]*='

say()  { printf '%s\n' "$*"; }
die()  { printf 'migrate-existing: %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<'EOF'
Usage: sudo ./migrate-existing.sh [--dry-run] [--send-test]
                                  [--monit-dir PATH] [--authwatch-dir PATH]
                                  [--uu-dir PATH]

Migrates an existing monit-brevo + authwatch + uu-brevo-notify setup to the
shared brevo-alert command and /etc/brevo-alert/brevo.env.

  --dry-run            show what would change without changing anything
  --send-test          send one real test email at the end (default: no email)
  --monit-dir PATH     path to the monit-brevo checkout
  --authwatch-dir PATH path to the authwatch checkout
  --uu-dir PATH        path to the uu-brevo-notify checkout

The default checkout paths are siblings of this repository.
EOF
}

parse_args() {
    while (( $# )); do
        case "$1" in
            --dry-run)
                DRY_RUN=1
                shift
                ;;
            --send-test)
                SEND_TEST=1
                shift
                ;;
            --monit-dir)
                [[ $# -ge 2 && -n $2 ]] || die "--monit-dir requires a path"
                MONIT_DIR=$2
                shift 2
                ;;
            --authwatch-dir)
                [[ $# -ge 2 && -n $2 ]] || die "--authwatch-dir requires a path"
                AUTHWATCH_DIR=$2
                shift 2
                ;;
            --uu-dir)
                [[ $# -ge 2 && -n $2 ]] || die "--uu-dir requires a path"
                UU_DIR=$2
                shift 2
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                die "unknown option: $1 (see --help)"
                ;;
        esac
    done
}

require_root() {
    (( EUID == 0 )) || die "must be run as root (use sudo)"
}

need_file() {
    [[ -f $1 ]] || die "missing required file: $1"
}

check_repo_files() {
    local file
    for file in \
        "$SHARED_DIR/install.sh" "$SHARED_DIR/brevo-alert" \
        "$SHARED_DIR/logrotate-brevo-alert" \
        "$AUTHWATCH_DIR/authwatch.sh" "$AUTHWATCH_DIR/authwatch.service" \
        "$UU_DIR/install.sh" "$UU_DIR/uu-brevo-notify.sh" \
        "$UU_DIR/config.example.conf" \
        "$UU_DIR/systemd/uu-reboot-notify.service" \
        "$UU_DIR/systemd/uu-reboot-notify.timer" \
        "$UU_DIR/systemd/apt-daily-upgrade.service.d/uu-brevo-notify.conf" \
        "$MONIT_DIR/install.sh" "$MONIT_DIR/monit-configure" \
        "$MONIT_DIR/monit-brevo-alert.sh" "$MONIT_DIR/check-oom.sh" \
        "$MONIT_DIR/check-zombies.sh" "$MONIT_DIR/logrotate-monit-brevo"; do
        need_file "$file"
    done

    command -v systemctl >/dev/null 2>&1 || die "systemctl not found; systemd is required"
    command -v apt-get >/dev/null 2>&1 || die "apt-get not found"
}

# --------------------------------------------------------------- configs ----

require_safe_config_file() {
    local file=$1
    [[ ! -L $file ]] || die "config must not be a symlink: $file"
    [[ -f $file ]] || die "config is not a regular file: $file"
    [[ -r $file ]] || die "cannot read config: $file"
}

# Credential sources are sourced as root, so also refuse group/world access
# and non-root ownership before executing them.
require_trusted_config_file() {
    local file=$1 meta owner mode
    require_safe_config_file "$file"
    meta="$(stat -c '%u %a' "$file")" || die "cannot stat config: $file"
    owner=${meta%% *}
    mode=${meta##* }
    [[ $owner == "$EUID" ]] \
        || die "config must be owned by uid $EUID: $file (owner uid $owner)"
    [[ $mode =~ ^[0-7]{3,4}$ ]] || die "unexpected config mode '$mode' on $file"
    (( (8#$mode & 077) == 0 )) \
        || die "config must not be group/world accessible: $file (mode $mode)"
}

config_has_legacy_credentials() {
    grep -qE "$CRED_RE" "$1" 2>/dev/null
}

# Load the canonical shared settings, or map legacy authwatch/uu names.
# Values are transferred base64-encoded so quoting/newlines survive and no
# secret is ever written to stdout or the terminal.
load_values() {
    local file=$1 layout=$2 encoded
    require_trusted_config_file "$file"

    encoded="$(
        set +u
        # shellcheck source=/dev/null
        . "$file" >/dev/null 2>&1
        if [[ $layout == legacy ]]; then
            _api=${BREVO_API_KEY:-}
            _sender=${SENDER_EMAIL:-}
            _name=${SENDER_NAME:-}
            _to=${RECIPIENT_EMAIL:-}
        else
            _api=${BREVO_API_KEY:-}
            _sender=${BREVO_SENDER_EMAIL:-}
            _name=${BREVO_SENDER_NAME:-}
            _to=${ALERT_RECIPIENT_EMAIL:-}
        fi
        _enc() { printf '%s' "$1" | base64 | tr -d '\n'; }
        printf '%s\n%s\n%s\n%s\n' \
            "$(_enc "$_api")" "$(_enc "$_sender")" \
            "$(_enc "$_name")" "$(_enc "$_to")"
    )" || die "cannot read settings from $file"

    local -a fields=()
    mapfile -t fields <<<"$encoded"
    [[ ${#fields[@]} -eq 4 ]] || die "unexpected settings format from $file"
    API_KEY="$(printf '%s' "${fields[0]}" | base64 -d)"
    SENDER="$(printf '%s' "${fields[1]}" | base64 -d)"
    SENDER_NAME="$(printf '%s' "${fields[2]}" | base64 -d)"
    RECIPIENT="$(printf '%s' "${fields[3]}" | base64 -d)"

    [[ -n $API_KEY ]] || die "Brevo API key is empty in $file"
    [[ -n $SENDER ]] || die "sender address is empty in $file"
    [[ -n $RECIPIENT ]] || die "recipient address is empty in $file"
}

select_credentials_source() {
    local file

    if [[ -e $TARGET_SHARED_CONFIG || -L $TARGET_SHARED_CONFIG ]]; then
        load_values "$TARGET_SHARED_CONFIG" canonical
        SOURCE_DESC="$TARGET_SHARED_CONFIG (already installed; kept)"
        NEED_SHARED_WRITE=0
        return 0
    fi

    for file in "$MONIT_ENV" "$AUTHWATCH_CONF" "$UU_CONF"; do
        if [[ -e $file && ! -L $file && -f $file ]] && config_has_legacy_credentials "$file"; then
            if [[ $file == "$MONIT_ENV" ]]; then
                load_values "$file" canonical
                SOURCE_DESC="$file (monit-brevo credentials)"
            else
                load_values "$file" legacy
                SOURCE_DESC="$file (legacy component credentials)"
            fi
            NEED_SHARED_WRITE=1
            return 0
        fi
    done

    die "no Brevo credentials found in $TARGET_SHARED_CONFIG, $MONIT_ENV, $AUTHWATCH_CONF or $UU_CONF"
}

escape_shell_value() {
    printf '%s' "$1" | sed 's/[\\"$`]/\\&/g'
}

write_canonical_config() {
    local dest=$1

    (
        umask 077
        printf '# Shared Brevo delivery settings for brevo-alert (root:root, mode 600).\n'
        printf '# Generated by migrate-existing.sh from existing credentials.\n\n'
        printf 'BREVO_API_KEY="%s"\n' "$(escape_shell_value "$API_KEY")"
        printf 'BREVO_SENDER_EMAIL="%s"\n' "$(escape_shell_value "$SENDER")"
        printf 'ALERT_RECIPIENT_EMAIL="%s"\n' "$(escape_shell_value "$RECIPIENT")"
        if [[ -n $SENDER_NAME ]]; then
            printf 'BREVO_SENDER_NAME="%s"\n' "$(escape_shell_value "$SENDER_NAME")"
        fi
    ) >"$dest"
    chmod 600 "$dest"
}

# Print only the active tuning assignments from an old component config.
# Comments/blank lines and credential assignments are dropped, so a migration
# is deterministic and re-running it produces identical files.
filter_config() {
    local file=$1
    awk '
        function is_cred(line) {
            return line ~ /^[[:space:]]*((export|readonly)[[:space:]]+)?(BREVO_API_KEY|SENDER_EMAIL|SENDER_NAME|RECIPIENT_EMAIL|BREVO_SENDER_EMAIL|BREVO_SENDER_NAME|ALERT_RECIPIENT_EMAIL)[[:space:]]*=/
        }
        BEGIN { n = 0 }
        {
            if ($0 ~ /^[[:space:]]*$/ || $0 ~ /^[[:space:]]*#/) next
            if (is_cred($0)) next
            lines[++n] = $0
        }
        END {
            for (i = 1; i <= n; i++) print lines[i]
        }
    ' "$file"
}

sanitize_component_config() {
    local kind=$1 file=$2 tmp header
    tmp="$TMP_DIR/$kind.conf"

    if [[ ! -e $file && ! -L $file ]]; then
        say "$file not present; nothing to sanitize"
        return 0
    fi
    require_safe_config_file "$file"

    case "$kind" in
        authwatch)
            header='# /etc/authwatch.conf -- root:root, mode 600.
#
# Detection tunables only. Brevo delivery credentials and transport live in
# /etc/brevo-alert/brevo.env and are owned by brevo-alert.'
            ;;
        uu)
            header='# /etc/uu-brevo-notify.conf -- root:root, mode 600.
#
# Reboot reminder tuning only. Brevo delivery credentials and transport live
# in /etc/brevo-alert/brevo.env and are owned by brevo-alert.'
            ;;
        *) die "internal error: unknown config kind $kind" ;;
    esac

    {
        printf '%s\n\n' "$header"
        filter_config "$file"
    } >"$tmp"

    if [[ $kind == uu ]] \
        && ! grep -qE '^[[:space:]]*REBOOT_REMIND_HOURS[[:space:]]*=' "$tmp"; then
        printf 'REBOOT_REMIND_HOURS=0\n' >>"$tmp"
    fi

    bash -n "$tmp" || die "sanitized config failed syntax check: $kind"
    if cmp -s "$tmp" "$file"; then
        say "$file already sanitized (unchanged)"
        return 0
    fi

    install -m 600 -o root -g root "$tmp" "$file"
    say "sanitized $file (credentials removed, tunables kept)"
}

backup_path() {
    local src=$1 name=$2
    if [[ -e $src || -L $src ]]; then
        cp -a -- "$src" "$BACKUP_DIR/$name"
        say "backed up $src"
    fi
}

# --------------------------------------------------------------- migration ---

plan_overview() {
    local shared_action="reuse existing $TARGET_SHARED_CONFIG"
    if (( NEED_SHARED_WRITE )); then
        shared_action="create $TARGET_SHARED_CONFIG (600 root:root)"
    fi

    cat <<EOF
Migration plan (DRY RUN — nothing will be changed)
===================================================

Credentials source : $SOURCE_DESC (values not displayed)
Shared config      : $shared_action
Shared installer   : $SHARED_DIR/install.sh --skip-test (then validate with --test --dry-run)
Authwatch          : install $AUTHWATCH_DIR/authwatch.sh + unit
                     sanitize $AUTHWATCH_CONF (keep detection tunables)
                     restart authwatch if it is active
uu-brevo-notify    : sanitize $UU_CONF (keep REBOOT_REMIND_HOURS)
                     run $UU_DIR/install.sh
monit-brevo        : run $MONIT_DIR/install.sh --skip-test
                     (regenerated Monit config no longer checks /run/reboot-required)
Cleanup            : after verification remove obsolete $MONIT_ENV
Test email         : skipped in dry-run (omit --dry-run and pass --send-test to send one)
Backups            : a root-only backup directory would be created under /root
EOF
}

trap_cleanup() {
    local rc=$?
    trap - EXIT
    if [[ -n $TMP_DIR && -d $TMP_DIR ]]; then
        rm -rf -- "$TMP_DIR"
    fi
    if (( rc != 0 )) && [[ -n $BACKUP_DIR && -d $BACKUP_DIR ]]; then
        printf 'migrate-existing: failed; backups remain at %s\n' "$BACKUP_DIR" >&2
    fi
    exit "$rc"
}

run_migration() {
    trap trap_cleanup EXIT

    BACKUP_DIR="$(mktemp -d "/root/brevo-alert-migration-$(date +%Y%m%d-%H%M%S).XXXXXX")"
    chmod 700 "$BACKUP_DIR"
    TMP_DIR="$(mktemp -d)"
    chmod 700 "$TMP_DIR"
    say "Backup directory: $BACKUP_DIR"

    backup_path "$TARGET_SHARED_CONFIG" "shared-brevo.env"
    backup_path "$MONIT_ENV" "monit-brevo.env"
    backup_path "$AUTHWATCH_CONF" "authwatch.conf"
    backup_path "$UU_CONF" "uu-brevo-notify.conf"

    say ""
    say "== 1/6: shared brevo-alert =="
    local -a shared_args=(--skip-test)
    if (( NEED_SHARED_WRITE )); then
        write_canonical_config "$TMP_DIR/brevo.env"
        shared_args+=(--env-file "$TMP_DIR/brevo.env")
    else
        # Keep the already installed shared config; do not let a local
        # checkout's ./brevo.env replace it on a re-run.
        shared_args+=(--env-file "$TARGET_SHARED_CONFIG")
    fi
    "$SHARED_DIR/install.sh" "${shared_args[@]}"
    /usr/local/bin/brevo-alert --test --dry-run >/dev/null \
        || die "shared brevo-alert validation failed (run brevo-alert --test --dry-run)"

    say ""
    say "== 2/6: authwatch =="
    install -m 755 -o root -g root "$AUTHWATCH_DIR/authwatch.sh" /usr/local/bin/authwatch.sh
    install -m 644 -o root -g root "$AUTHWATCH_DIR/authwatch.service" /etc/systemd/system/authwatch.service
    sanitize_component_config authwatch "$AUTHWATCH_CONF"
    systemctl daemon-reload
    if systemctl is-active --quiet authwatch; then
        systemctl restart authwatch
        say "authwatch restarted"
    else
        say "authwatch is not active; left stopped"
    fi

    say ""
    say "== 3/6: uu-brevo-notify =="
    sanitize_component_config uu "$UU_CONF"
    "$UU_DIR/install.sh"

    say ""
    say "== 4/6: monit-brevo =="
    "$MONIT_DIR/install.sh" --skip-test

    say ""
    say "== 5/6: verify shared setup =="
    local shared_meta
    shared_meta="$(stat -c '%a %U %G' "$TARGET_SHARED_CONFIG" 2>/dev/null || true)"
    [[ $shared_meta == "600 root root" ]] \
        || die "$TARGET_SHARED_CONFIG must be mode 600 owned by root:root (found: $shared_meta)"
    /usr/local/bin/brevo-alert --test --dry-run >/dev/null \
        || die "shared brevo-alert dry-run validation failed"

    local file
    for file in "$AUTHWATCH_CONF" "$UU_CONF"; do
        if [[ -f $file ]] && grep -qE "$CRED_RE" "$file"; then
            die "credential settings remain in $file; leaving $MONIT_ENV in place"
        fi
    done
    if [[ -f /etc/monit/conf.d/extra-checks ]] \
        && grep -q 'reboot-required' /etc/monit/conf.d/extra-checks; then
        die "Monit extra-checks still references reboot-required; leaving $MONIT_ENV in place"
    fi

    if [[ -e $MONIT_ENV || -L $MONIT_ENV ]]; then
        rm -f -- "$MONIT_ENV"
        say "removed obsolete $MONIT_ENV (backup kept in $BACKUP_DIR)"
    fi

    say ""
    say "== 6/6: final checks =="
    local service
    for service in monit authwatch; do
        if systemctl is-active --quiet "$service"; then
            say "$service: active"
        else
            say "$service: not active"
        fi
    done
    if systemctl is-active --quiet uu-reboot-notify.timer; then
        say "uu-reboot-notify.timer: active"
    else
        say "uu-reboot-notify.timer: not active"
    fi

    if (( SEND_TEST )); then
        say "Sending one real test email through brevo-alert..."
        /usr/local/bin/brevo-alert --test \
            || die "real test email failed; check /var/log/brevo-alert.log"
        say "Test email sent."
    else
        say "No test email sent (pass --send-test to send one)."
    fi

    cat <<EOF

Migration complete.
  Shared config : $TARGET_SHARED_CONFIG (600 root:root)
  Backups       : $BACKUP_DIR (root-only; contains old credentials; delete when satisfied)
  Delivery log  : /var/log/brevo-alert.log
  Component logs: /var/log/monit-brevo.log /var/log/uu-brevo-notify.log

Next steps:
  sudo /usr/local/bin/brevo-alert --test
  sudo /usr/local/bin/uu-brevo-notify.sh test --dry-run
  sudo monit status
  tail -n 20 /var/log/brevo-alert.log

Pending reboots are now handled by uu-brevo-notify's timer and units; Monit no
longer has a reboot_required check.
EOF
}

main() {
    parse_args "$@"
    require_root
    check_repo_files
    select_credentials_source

    if (( DRY_RUN )); then
        plan_overview
        return 0
    fi

    run_migration
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
fi
