#!/usr/bin/env bash
#
# install.sh - install the shared brevo-alert delivery CLI on Debian.
#
# Usage:
#   sudo ./install.sh [--dry-run] [--skip-test] [--env-file PATH]
#
# Expects a credentials file:
#   BREVO_API_KEY=...
#   BREVO_SENDER_EMAIL=verified-sender@example.com
#   ALERT_RECIPIENT_EMAIL=you@example.com
#   BREVO_SENDER_NAME=optional
#
# Without --env-file the installer looks for ./brevo.env next to this script,
# then for the already installed /etc/brevo-alert/brevo.env.
# Idempotent: re-running updates the CLI and logrotate rule without replacing
# the installed credentials file with itself. The one-time test email is
# skipped with --skip-test.

set -euo pipefail

HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
DRY_RUN=0
SKIP_TEST=0
ENV_FILE=""
ENV_SOURCE=""

usage() {
    cat <<EOF
Usage: $(basename "$0") [--dry-run] [--skip-test] [--env-file PATH]

  --dry-run       show what would be installed and configured
  --skip-test     do not send the Brevo test email
  --env-file PATH read credentials from PATH instead of ./brevo.env

Without --env-file the installer looks for ./brevo.env next to this script,
then for the already installed /etc/brevo-alert/brevo.env.
EOF
}

die() {
    printf 'install: %s\n' "$*" >&2
    exit 1
}

note() {
    printf '  %s\n' "$*"
}

run() {
    if (( DRY_RUN )); then
        note "[dry-run] $*"
    else
        "$@"
    fi
}

parse_args() {
    while (($#)); do
        case "$1" in
            --dry-run)
                DRY_RUN=1
                shift
                ;;
            --skip-test)
                SKIP_TEST=1
                shift
                ;;
            --env-file)
                [[ $# -ge 2 && -n $2 ]] || die "--env-file requires a path"
                ENV_FILE=$2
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
    (( EUID == 0 )) || die "run as root: sudo $0"
}

resolve_env_file() {
    if [[ -n $ENV_FILE ]]; then
        [[ -r $ENV_FILE ]] || die "cannot read env file: $ENV_FILE"
        ENV_SOURCE=$ENV_FILE
        return
    fi
    if [[ -r "$HERE/brevo.env" ]]; then
        ENV_FILE="$HERE/brevo.env"
        ENV_SOURCE="$HERE/brevo.env"
    elif [[ -r /etc/brevo-alert/brevo.env ]]; then
        ENV_FILE=/etc/brevo-alert/brevo.env
        ENV_SOURCE="/etc/brevo-alert/brevo.env (already installed)"
    else
        die "no credentials found; copy brevo.env.example to brevo.env, edit it, or use --env-file PATH"
    fi
}

validate_env() {
    (
        set -u
        # shellcheck source=/dev/null
        . "$ENV_FILE"
        [[ -n ${BREVO_API_KEY:-} ]] || {
            printf 'install: BREVO_API_KEY is empty in %s\n' "$ENV_FILE" >&2
            exit 1
        }
        [[ -n ${BREVO_SENDER_EMAIL:-} ]] || {
            printf 'install: BREVO_SENDER_EMAIL is empty in %s\n' "$ENV_FILE" >&2
            exit 1
        }
        [[ -n ${ALERT_RECIPIENT_EMAIL:-} ]] || {
            printf 'install: ALERT_RECIPIENT_EMAIL is empty in %s\n' "$ENV_FILE" >&2
            exit 1
        }
    ) || exit 1
}

print_plan() {
    cat <<EOF
brevo-alert install plan
========================

  credentials : $ENV_SOURCE
  target env  : /etc/brevo-alert/brevo.env (600 root:root)
  CLI         : /usr/local/bin/brevo-alert
  logrotate   : /etc/logrotate.d/brevo-alert
  delivery log: /var/log/brevo-alert.log
  packages    : curl jq ca-certificates (apt-get --no-install-recommends)
  test email  : $([[ $SKIP_TEST == 1 ]] && echo 'skipped (--skip-test)' || echo 'sent after install')

EOF
}

install_packages() {
    if ! command -v apt-get >/dev/null 2>&1; then
        die "apt-get not found; install curl, jq and ca-certificates manually"
    fi
    run apt-get update -qq
    run apt-get install -y --no-install-recommends curl jq ca-certificates
}

install_files() {
    run install -d -m 700 -o root -g root /etc/brevo-alert

    if [[ "$ENV_FILE" -ef /etc/brevo-alert/brevo.env ]]; then
        run chmod 600 /etc/brevo-alert/brevo.env
        run chown root:root /etc/brevo-alert/brevo.env
    else
        run install -m 600 -o root -g root "$ENV_FILE" /etc/brevo-alert/brevo.env
    fi

    run install -m 755 -o root -g root "$HERE/brevo-alert" /usr/local/bin/brevo-alert
    run install -m 644 -o root -g root "$HERE/logrotate-brevo-alert" /etc/logrotate.d/brevo-alert

    if [[ -e /var/log/brevo-alert.log ]]; then
        run chmod 600 /var/log/brevo-alert.log
        run chown root:root /var/log/brevo-alert.log
    fi
}

print_summary() {
    cat <<'EOF'

Installed:
  /usr/local/bin/brevo-alert
  /etc/brevo-alert/brevo.env              (600 root:root)
  /etc/logrotate.d/brevo-alert

Manage credentials only in /etc/brevo-alert/brevo.env. Delivery results go to
/var/log/brevo-alert.log (and journald via logger).

Next steps:
  sudo /usr/local/bin/brevo-alert --test
  tail -f /var/log/brevo-alert.log
EOF
}

main() {
    parse_args "$@"
    (( DRY_RUN )) || require_root
    resolve_env_file
    validate_env

    if (( DRY_RUN )); then
        print_plan
        return 0
    fi

    install_packages
    install_files

    if (( ! SKIP_TEST )); then
        if ! /usr/local/bin/brevo-alert --test; then
            die "test email failed; check /var/log/brevo-alert.log and /etc/brevo-alert/brevo.env"
        fi
        printf '\nTest email sent.\n'
    else
        printf '\nTest email skipped (--skip-test).\n'
    fi

    print_summary
}

main "$@"
