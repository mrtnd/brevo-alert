# brevo-alert

[![mermaid](https://github.com/mrtnd/brevo-alert/actions/workflows/mermaid.yml/badge.svg)](https://github.com/mrtnd/brevo-alert/actions/workflows/mermaid.yml)

One shared Brevo delivery command for host monitoring and alert scripts. It
owns the Brevo Transactional Email API credentials, transport, log and test
message; each alert producer keeps its own detection, message formatting,
cooldowns, deduplication and state.

No local MTA is installed or used.

## How it works

```mermaid
flowchart TD
    subgraph P["Alert producers (own their own policy/state)"]
        M["monit-brevo-alert.sh"]
        A["authwatch.sh"]
        U["uu-brevo-notify.sh"]
    end

    M -->|"--subject / --test"| CLI
    A -->|"--subject / --test"| CLI
    U -->|"--subject / --test"| CLI

    CLI["/usr/local/bin/brevo-alert"]
    CLI --> CFG["read /etc/brevo-alert/brevo.env<br/>600 root:root"]
    CFG --> JSON["build JSON with jq"]
    JSON --> POST["curl HTTPS POST<br/>api.brevo.com/v3/smtp/email"]
    POST -->|"2xx + messageId"| MAIL["Brevo delivers email"]
    POST -->|"2xx or error"| LOG["append to /var/log/brevo-alert.log"]
    CLI -->|"dry-run"| PREVIEW["print To/Subject/body<br/>no network, no log"]
```

The command never deduplicates or rate-limits; those are caller policies. It
returns explicit exit codes so callers can log a failure and keep monitoring:

- `0` sent successfully, or `--dry-run` preview printed.
- `1` transport/Brevo failure (timeout, HTTP error, missing `messageId`).
- `2` usage or configuration error (missing/invalid config, missing `jq`/`curl`).

## Requirements

- Linux/POSIX-like host with Bash, root access for the installed credentials.
- `curl`, `jq` and `ca-certificates` (the installer pulls them with
  `--no-install-recommends`).
- A Brevo account with a verified sender address and an API key.

## Install

```sh
git clone https://github.com/mrtnd/brevo-alert.git
cd brevo-alert
cp brevo.env.example brevo.env
chmod 600 brevo.env
$EDITOR brevo.env
sudo ./install.sh --dry-run
sudo ./install.sh
```

`install.sh` options:

| Option | Meaning |
| --- | --- |
| `--dry-run` | Print the plan; install nothing, send no mail |
| `--skip-test` | Do not send the one test email after installing |
| `--env-file PATH` | Read credentials from `PATH` instead of `./brevo.env` |

Without `--env-file`, the installer uses `./brevo.env` next to the script,
then an already installed `/etc/brevo-alert/brevo.env` (for idempotent
re-runs). It installs `/etc/brevo-alert/brevo.env` with mode 600 and ownership
root:root, inside a mode-700 `/etc/brevo-alert` directory. The repository
never tracks `brevo.env` (it is gitignored; only `brevo.env.example` is
tracked).

During a normal install, `install.sh` sends one real test message via
`brevo-alert --test` and fails loudly if Brevo rejects it. Use `--skip-test`
if you will test later.

## Configuration

`/etc/brevo-alert/brevo.env` is a root-owned shell fragment sourced by
`brevo-alert` as root. It must be a regular file (not a symlink), owned by the
running user (`root` for system use), with no group/world permissions
(normally mode `600`). Unsafe or missing config exits `2`.

| Variable | Required | Meaning |
| --- | --- | --- |
| `BREVO_API_KEY` | yes | Brevo API key (`xkeysib-...`) |
| `BREVO_SENDER_EMAIL` | yes | Verified sender address |
| `ALERT_RECIPIENT_EMAIL` | yes | Alert recipient |
| `BREVO_SENDER_NAME` | no | Sender display name (defaults to short hostname) |

The file is trusted shell code because it is sourced as root; keep it
root-only and never commit it. The repo's `brevo.env.example` contains
placeholders only.

## Usage

```sh
# Send an email; body comes from stdin
printf 'body text\n' | brevo-alert --subject '[host] alert subject'

# Validate config and render the exact email without sending/logging
printf 'body text\n' | brevo-alert --subject '[host] alert subject' --dry-run

# Send the fixed shared delivery test
brevo-alert --test
brevo-alert --test --dry-run

# Use an alternate config for a one-off test
brevo-alert --test --dry-run --config /path/to/brevo.env
```

`--subject` is required for normal sends and must be a single line; the body
must be non-empty and is read from standard input. `--test` uses a fixed
neutral subject (`[short-hostname] brevo-alert delivery test`) and body, and
cannot be combined with `--subject`. `--dry-run` still validates usage and
config and prints:

```
--- DRY RUN: email not sent ---
To: you@example.com
Subject: ...

body text
```

A dry run makes no network request and writes no delivery log. In normal mode
the sender/recipient come from the shared config.

## Delivery, log and security

- Endpoint is fixed to `https://api.brevo.com/v3/smtp/email`.
- The payload is built with `jq` and sent with `curl` using `--max-time 20`,
  `--connect-timeout 5`, `--retry 2 --retry-delay 2`, `--fail-with-body` and
  `--data-binary @-`. Success requires both a 2xx status (`20[0-2]`) and a
  non-empty `.messageId` in the JSON response.
- The API key is passed to `curl` through a header file on a file descriptor,
  never in process arguments, and is never written to logs.
- Delivery results and failures are appended to `/var/log/brevo-alert.log`
  (mode `600`, root:root) and `logger -t brevo-alert`. Log lines include the
  subject, HTTP/messageId or truncated error detail; no credentials.
- `/etc/logrotate.d/brevo-alert` rotates the log weekly, keeps 4 compressed
  rotations, and creates replacements with mode `600 root root`.
- Dry runs do not write the shared log. Failures never auto-delete the log or
  stop callers; callers decide how to handle the non-zero exit status.
- Delivery is synchronous; callers should expect a network outage to block for
  up to about a minute because of the timeouts and retries.

## Consumers

Install `brevo-alert` first, then install each producer; their installers
require `brevo-alert` on the path and fail with a clear prerequisite error if
it is missing. Producers keep their own logs/state and never store Brevo
credentials:

- **[monit-brevo](https://github.com/mrtnd/monit-brevo)** — Monit checks;
  wrapper keeps severity/recovery gating and per-rule cooldown state.
- **[authwatch](https://github.com/mrtnd/authwatch)** — authentication audit
  and detection; keeps cooldown/hourly cap state.
- **[uu-brevo-notify](https://github.com/mrtnd/uu-brevo-notify)** —
  unattended-upgrades and pending-reboot alerts; owns
  `/run/reboot-required` reminders.

## Migrating from separate Brevo configs

`migrate-existing.sh` converts an existing host that has the old split
installations (each project with its own Brevo credentials in
`/etc/monit/brevo.env`, `/etc/authwatch.conf` and/or
`/etc/uu-brevo-notify.conf`) to this shared setup. It is meant to be run by
you with `sudo`:

```sh
# From the updated brevo-alert checkout, with sibling checkouts of the
# updated monit-brevo, authwatch and uu-brevo-notify repositories:
cd /home/martin/brevo-alert
sudo ./migrate-existing.sh --dry-run   # read-only plan; no writes or mail
sudo ./migrate-existing.sh             # apply; no test email by default
# optional, after everything else succeeded:
sudo ./migrate-existing.sh --send-test
```

If the repositories live elsewhere, pass `--monit-dir PATH`,
`--authwatch-dir PATH` and/or `--uu-dir PATH`. The script requires root even
for `--dry-run` because it reads root-only configs; dry-run only prints the
plan and never displays credential values. It is idempotent and re-runnable.

What it does:

1. Finds credentials without printing or logging them: prefers an already
   installed `/etc/brevo-alert/brevo.env`, then `/etc/monit/brevo.env`, then
   legacy credentials in `/etc/authwatch.conf` or `/etc/uu-brevo-notify.conf`.
   Credential source files must be root-owned and not group/world accessible.
2. Creates a root-only backup directory under
   `/root/brevo-alert-migration-<timestamp>.*` (contains old credential files;
   delete it once you are satisfied) and records which files existed.
3. Installs the shared `brevo-alert` CLI/config via this repo's `install.sh
   --skip-test`, then validates with `brevo-alert --test --dry-run` (no mail).
4. Installs the updated `authwatch.sh` and unit, rewrites `/etc/authwatch.conf`
   to tuning-only (credential assignments removed, values preserved;
   comments dropped), reloads systemd and restarts `authwatch` only if it was
   active.
5. Rewrites `/etc/uu-brevo-notify.conf` to tuning-only (preserving
   `REBOOT_REMIND_HOURS`, default `0`), then runs `uu-brevo-notify`'s
   `install.sh` to install scripts/units and enable the timer. The reboot
   check is owned by this component, not Monit.
6. Runs `monit-brevo`'s `install.sh --skip-test`; regenerated
   `/etc/monit/conf.d/extra-checks` no longer contains the
   `/run/reboot-required` check, while Monit is restarted with the updated
   alert wrapper using shared delivery.
7. Verifies shared config permissions (`600 root:root`), validates the shared
   tool in dry-run mode, confirms legacy credential assignments are gone from
   both tuning configs and no reboot check remains in Monit, then removes the
   obsolete `/etc/monit/brevo.env`. State directories and logs are preserved.
8. Prints service/log/backup status. Only `--send-test` sends a real test
   email, at the very end, after all checks pass. Nothing is rebooted.

The script never rewrites `/etc/brevo-alert/brevo.env` if it already exists,
never prints secret values, and leaves old tuning configs usable if re-run.
If any step fails, temp files are cleaned, backups remain under `/root`, and
the failing step's error is shown. After success, verify and clean up old logs
as needed:

```sh
sudo /usr/local/bin/brevo-alert --test --dry-run
sudo /usr/local/bin/uu-brevo-notify.sh test --dry-run
sudo monit status
systemctl status authwatch uu-reboot-notify.timer
tail -n 20 /var/log/brevo-alert.log
```

(The Monit wrapper sends a real test through `monit-brevo-alert.sh TEST`; use
`sudo brevo-alert --test --dry-run` for a no-mail validation of the shared
path.)

## Repository layout

```
.
├── brevo-alert               shared delivery CLI
├── brevo.env.example         credentials template (placeholders only)
├── install.sh                shared installer (--dry-run, --skip-test, --env-file)
├── logrotate-brevo-alert     shared delivery log rotation
├── migrate-existing.sh       migrator for the old split installations
├── tests/run-tests.sh        offline transport/config tests (stub curl)
└── .github/workflows/mermaid.yml
```

## Tests

```sh
./tests/run-tests.sh
```

The suite is offline: it uses a fake `curl` and temporary config/log paths,
checks config validation and dry-run privacy, verifies the API key is never in
`curl`'s argv and is passed via a header file, and covers HTTP/response
failures. It does not send real email or touch system paths.

## License

Not specified yet.
