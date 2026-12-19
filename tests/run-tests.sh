#!/usr/bin/env bash
#
# Offline tests for brevo-alert. No real email is sent: curl is replaced by a
# small stub that captures the request and returns a canned response.

set -uo pipefail

HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/../brevo-alert"
TMP="$(mktemp -d /tmp/brevo-alert-tests.XXXXXX)" || exit 1
trap 'rm -rf "$TMP"' EXIT

PASS=0
FAIL=0

pass() { PASS=$((PASS + 1)); printf 'ok   - %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf 'FAIL - %s\n' "$1" >&2; }
check() {
    local desc=$1
    shift
    if "$@"; then pass "$desc"; else fail "$desc"; fi
}

CONFIG="$TMP/brevo.env"
LOG="$TMP/brevo-alert.log"
mkdir -p "$TMP/bin"

write_config() {
    local api_key=${1-super-secret-key}
    local sender_name=${2-Test Host}
    local extra=""
    if [[ $sender_name != "__omit__" ]]; then
        extra="BREVO_SENDER_NAME=\"$sender_name\""
    fi
    (
        umask 077
        cat >"$CONFIG" <<EOF
BREVO_API_KEY="$api_key"
BREVO_SENDER_EMAIL="sender@example.com"
ALERT_RECIPIENT_EMAIL="to@example.com"
$extra
EOF
    )
}

cat >"$TMP/bin/curl" <<'EOF'
#!/usr/bin/env bash
set -uo pipefail
printf '%s\n' "$@" >"$FAKE_CURL_ARGS"

out=""
header=""
while (($#)); do
    case "$1" in
        -o) out=$2; shift 2 ;;
        -H) header=$2; shift 2 ;;
        -w|--max-time|--connect-timeout|--retry|--retry-delay|--data-binary|-X) shift 2 ;;
        *) shift ;;
    esac
done

cat >"$FAKE_CURL_PAYLOAD"

if [[ $header == @* ]]; then
    hdr=${header#@}
    if [[ -r $hdr ]]; then
        cat "$hdr" >"$FAKE_CURL_HEADER" 2>/dev/null || true
    fi
fi

code=${FAKE_HTTP_CODE:-201}
if [[ -n ${FAKE_RESPONSE+x} ]]; then
    response=$FAKE_RESPONSE
elif [[ $code == 2* ]]; then
    response='{"messageId":"<test@example.com>"}'
else
    response='{"message":"rejected"}'
fi
printf '%s' "$response" >"$out"
printf '%s' "$code"
if [[ $code != 2* ]]; then
    printf 'curl: (22) simulated HTTP failure\n' >&2
    exit 22
fi
EOF
chmod +x "$TMP/bin/curl"

run_alert() {
    PATH="$TMP/bin:$PATH" BREVO_ALERT_LOG="$LOG" "$SCRIPT" "$@"
}

write_config

# --- dry-run preview --------------------------------------------------------
out="$(printf 'hello body\n' | run_alert --config "$CONFIG" --subject 'Test subject' --dry-run 2>"$TMP/err")"
rc=$?
check "dry-run exits 0" test "$rc" -eq 0
check "dry-run prints marker" grep -qF -- '--- DRY RUN: email not sent ---' <<<"$out"
check "dry-run prints recipient" grep -qF -- 'To: to@example.com' <<<"$out"
check "dry-run prints subject" grep -qF -- 'Subject: Test subject' <<<"$out"
check "dry-run prints body" grep -qF -- 'hello body' <<<"$out"
check "dry-run does not print API key" bash -c '! grep -qF "super-secret-key" <<<"$1"' _ "$out$TMP/err"
check "dry-run writes no delivery log" test ! -e "$LOG"

out="$(run_alert --config "$CONFIG" --test --dry-run </dev/null 2>"$TMP/err")"
check "--test --dry-run exits 0" test "$?" -eq 0
check "--test subject" grep -qF "Subject: [$(hostname -s | cut -d. -f1)] brevo-alert delivery test" <<<"$out"
check "--test body" grep -qF 'This is a delivery test from brevo-alert' <<<"$out"
check "--test dry-run writes no log" test ! -e "$LOG"

# --- argument and config validation ----------------------------------------
run_alert --config "$CONFIG" --dry-run </dev/null >/dev/null 2>&1
check "missing --subject exits 2" test "$?" -eq 2
printf body | run_alert --config "$CONFIG" --test --subject nope >/dev/null 2>&1
check "--test with --subject exits 2" test "$?" -eq 2
printf body | run_alert --config "$CONFIG" --subject $'bad\nsubject' >/dev/null 2>&1
check "newline in subject exits 2" test "$?" -eq 2
printf '' | run_alert --config "$CONFIG" --subject empty >/dev/null 2>&1
check "empty body exits 2" test "$?" -eq 2
run_alert --config "$CONFIG" --bogus >/dev/null 2>&1
check "unknown option exits 2" test "$?" -eq 2
run_alert --config "$TMP/missing.env" --subject x --dry-run <<<body >/dev/null 2>&1
check "missing config exits 2" test "$?" -eq 2

cp -a "$CONFIG" "$TMP/bad-mode.env"
chmod 644 "$TMP/bad-mode.env"
run_alert --config "$TMP/bad-mode.env" --subject x --dry-run <<<body >/dev/null 2>&1
check "group/world-readable config exits 2" test "$?" -eq 2

ln -s "$CONFIG" "$TMP/link.env"
run_alert --config "$TMP/link.env" --subject x --dry-run <<<body >/dev/null 2>&1
check "symlink config exits 2" test "$?" -eq 2

write_config ""
run_alert --config "$CONFIG" --subject x --dry-run <<<body >/dev/null 2>&1
check "empty API key exits 2" test "$?" -eq 2
write_config

# --- successful transport through stub curl --------------------------------
export FAKE_CURL_ARGS="$TMP/args" FAKE_CURL_HEADER="$TMP/header" FAKE_CURL_PAYLOAD="$TMP/payload"
rm -f "$LOG" "$FAKE_CURL_ARGS" "$FAKE_CURL_HEADER" "$FAKE_CURL_PAYLOAD"
out="$(printf 'hello body\n' | run_alert --config "$CONFIG" --subject 'Test subject' 2>"$TMP/err")"
rc=$?
check "send exits 0" test "$rc" -eq 0
check "send prints nothing on success" test -z "$out"
check "curl received payload on stdin" test -s "$FAKE_CURL_PAYLOAD"
check "payload subject" jq -e '.subject == "Test subject"' "$FAKE_CURL_PAYLOAD" >/dev/null
check "payload body" jq -e '.textContent == "hello body"' "$FAKE_CURL_PAYLOAD" >/dev/null
check "payload sender and recipient" jq -e '.sender.name == "Test Host" and .sender.email == "sender@example.com" and .to[0].email == "to@example.com"' "$FAKE_CURL_PAYLOAD" >/dev/null
check "API key not in curl argv" bash -c '! grep -qF "super-secret-key" "$1"' _ "$FAKE_CURL_ARGS"
if [[ -s $FAKE_CURL_HEADER ]]; then
    check "API key passed in curl header file" grep -qF 'api-key: super-secret-key' "$FAKE_CURL_HEADER"
else
    fail "API key passed in curl header file (header file was not readable through @fd)"
fi
check "delivery log records success" grep -qF 'sent: Test subject' "$LOG"
check "delivery log omits API key" bash -c '! grep -qF "super-secret-key" "$1"' _ "$LOG"

# Default sender name when omitted from config.
write_config super-secret-key __omit__
rm -f "$FAKE_CURL_ARGS" "$FAKE_CURL_HEADER" "$FAKE_CURL_PAYLOAD"
printf 'body\n' | run_alert --config "$CONFIG" --subject 'Default name' >/dev/null 2>&1
check "default sender name is short hostname" jq -e --arg h "$(hostname -s | cut -d. -f1)" '.sender.name == $h' "$FAKE_CURL_PAYLOAD" >/dev/null
write_config

# --- Brevo/transport failures ----------------------------------------------
rm -f "$LOG"
out="$(printf 'hello\n' | FAKE_HTTP_CODE=500 run_alert --config "$CONFIG" --subject 'Server failure' 2>"$TMP/err")"
rc=$?
check "HTTP 500 exits 1" test "$rc" -eq 1
check "HTTP 500 is logged" grep -qF 'Brevo send failed' "$LOG"

rm -f "$LOG"
out="$(printf 'hello\n' | FAKE_HTTP_CODE=201 FAKE_RESPONSE='{}' run_alert --config "$CONFIG" --subject 'No message id' 2>"$TMP/err")"
rc=$?
check "response without messageId exits 1" test "$rc" -eq 1
check "missing messageId is logged" grep -qF 'missing messageId' "$LOG"

# --- installer dry-run ------------------------------------------------------
if "$HERE/../install.sh" --dry-run --skip-test --env-file "$CONFIG" >"$TMP/install-out" 2>&1; then
    pass "install.sh --dry-run succeeds"
else
    fail "install.sh --dry-run succeeds"
fi
check "install plan names shared config" grep -qF '/etc/brevo-alert/brevo.env' "$TMP/install-out"
check "install plan writes nothing" test ! -e /etc/brevo-alert/brevo.env

# --- migration config filtering --------------------------------------------
MIGRATE="$HERE/../migrate-existing.sh"
if bash -n "$MIGRATE"; then
    pass "migrate-existing.sh syntax is valid"
else
    fail "migrate-existing.sh syntax is valid"
fi

# shellcheck source=/dev/null
if source "$MIGRATE" >/dev/null 2>&1; then
    pass "migrate-existing.sh can be sourced for tests"
else
    fail "migrate-existing.sh can be sourced for tests"
fi

cat >"$TMP/legacy-authwatch.conf" <<'EOF'
# /etc/authwatch.conf -- root:root, mode 600.
#
# Brevo credentials and notes
BREVO_API_KEY="xkeysib-secret-value"
SENDER_EMAIL="sender@example.com"
SENDER_NAME="host"
RECIPIENT_EMAIL="to@example.com"

# Brute force settings
BRUTE_IP_COUNT=17
ALERT_COOLDOWN=900
EOF
chmod 600 "$TMP/legacy-authwatch.conf"
filtered="$(filter_config "$TMP/legacy-authwatch.conf")"
check "migration keeps tuning assignments" grep -qxF 'BRUTE_IP_COUNT=17' <<<"$filtered"
check "migration keeps later tuning assignment" grep -qxF 'ALERT_COOLDOWN=900' <<<"$filtered"
check "migration drops API key line" bash -c '! grep -q "xkeysib-secret-value\|BREVO_API_KEY" <<<"$1"' _ "$filtered"
check "migration drops legacy sender vars" bash -c '! grep -qE "(SENDER_EMAIL|SENDER_NAME|RECIPIENT_EMAIL)=" <<<"$1"' _ "$filtered"
check "migration filter drops comments/blanks" bash -c '! grep -qE "^(#|[[:space:]]*$)" <<<"$1"' _ "$filtered"
check "migration filter output is stable" test "$filtered" = "$(filter_config <(printf '%s\n' "$filtered"))"

cat >"$TMP/legacy-uu.conf" <<'EOF'
BREVO_API_KEY="xkeysib-secret"
SENDER_EMAIL="sender@example.com"
RECIPIENT_EMAIL="to@example.com"
REBOOT_REMIND_HOURS=12
EOF
chmod 600 "$TMP/legacy-uu.conf"
filtered="$(filter_config "$TMP/legacy-uu.conf")"
check "migration keeps reboot reminder tuning" grep -qxF 'REBOOT_REMIND_HOURS=12' <<<"$filtered"

# Escaping in the generated canonical config must round-trip shell values.
printf 'api$key`"\\\n\n' >"$TMP/key-raw"
IFS= read -r -d '' raw_key <"$TMP/key-raw" || true
API_KEY="$raw_key" SENDER='sender@example.com' RECIPIENT='to@example.com' SENDER_NAME='My Host'
# Use the script's helper directly in this shell.
SENDER="$SENDER" RECIPIENT="$RECIPIENT" SENDER_NAME="$SENDER_NAME" write_canonical_config "$TMP/generated.env"
chmod 600 "$TMP/generated.env"
bash -c 'set -u; . "$1"; printf "%s" "$BREVO_API_KEY"' _ "$TMP/generated.env" >"$TMP/loaded-key"
check "canonical config round-trips special API key and trailing newlines" cmp -s "$TMP/key-raw" "$TMP/loaded-key"
check "canonical config keeps recipient" bash -c 'set -u; . "$1"; [[ $ALERT_RECIPIENT_EMAIL == to@example.com && $BREVO_SENDER_NAME == "My Host" ]]' _ "$TMP/generated.env"

# New source checks for migration credentials.
cp "$TMP/generated.env" "$TMP/loose.env"
chmod 644 "$TMP/loose.env"
if ( load_values "$TMP/loose.env" canonical ) >/dev/null 2>"$TMP/err"; then
    fail "migration rejects group/world-readable credentials"
else
    pass "migration rejects group/world-readable credentials"
fi
check "migration rejection names permissions" grep -qF 'group/world' "$TMP/err"


printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
