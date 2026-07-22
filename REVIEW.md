# Code Review — Heartwire (EeePC Health Monitor)

Read-only audit. No code changes made. Reviewed at commit `f0af114`, plus the current uncommitted working-tree changes to `health-monitor.sh`.

---

## 1. Project summary

Heartwire is a single self-contained Bash script (`health-monitor.sh`, ~285 lines) that runs from cron every 5 minutes on a home Linux server (an EeePC). It checks disk/memory/CPU load/CPU temp, internet/DNS reachability, and auto-discovers listening TCP ports and running systemd services, sending Telegram alerts only on state *changes* (plus a daily heartbeat). `setup.sh` installs it to `/opt/health-monitor` and registers the cron job. There is no application framework, database, or test suite — architecture is "flat script + flat-file state" (`/var/lib/health-monitor/*.tsv` and `*.state` files as the persistence layer, `curl` to the Telegram Bot API as the only external integration).

---

## 2. Critical issues

### 2.1 Real Telegram bot token + chat ID hardcoded in the script (uncommitted, but about to be committed)
**File:** [health-monitor.sh:21-22](health-monitor.sh:21)
```bash
TELEGRAM_BOT_TOKEN="8531157253:AAGL_kHua4lYr73n8_3s2CLcoLzdqxDMvik"
TELEGRAM_CHAT_ID="5197340862"
```
The committed version on `origin/main` still has placeholders (`PUT_YOUR_BOT_TOKEN_HERE`), but the current working-tree diff replaces them with what looks like a live bot token and chat ID. If this gets committed and pushed to the public GitHub remote (`snakemjk/heartwire`), the token is in git history forever — removing it later doesn't undo the exposure (anyone can pull the earlier commit, and if it's ever been pushed, it may already be scraped by bots that watch GitHub for leaked tokens). Anyone with the token can send messages as your bot and, if the bot is added to any group, read `getUpdates`.

**Why it matters:** credential leak → a rotated token is the only real remediation once pushed; until then it's a live secret sitting in a repo pointed at GitHub.

**Suggested fix:** Revoke/regenerate the token via @BotFather now regardless (treat it as burned since it touched a file destined for git). Move both values out of the tracked script — source them from an untracked config file (e.g. `/opt/health-monitor/health-monitor.env`, or a local `.env` excluded via `.gitignore`) or environment variables, and keep only placeholders in the tracked script, as the original commit did. Add a `.gitignore` for any local config/secrets file. Also add a pre-commit check or just habit: never fill in real values in the file you `git add`.

### 2.2 First-run false "recovered" spam on every basic health check
**File:** [health-monitor.sh:70-84](health-monitor.sh:70), used at [health-monitor.sh:214](health-monitor.sh:214), [226](health-monitor.sh:226), [237](health-monitor.sh:237), [253](health-monitor.sh:253), [261](health-monitor.sh:261), [268](health-monitor.sh:268)

`report()` compares the new status to `get_state()`, which returns the string `"UNKNOWN"` when no `.state` file exists yet (line 67: `[ -f "$f" ] && cat "$f" || echo "UNKNOWN"`). On a brand-new install, every single check's previous state is `"UNKNOWN"`. Since `"OK" != "UNKNOWN"` is true, `report()` takes the *else* branch and sends a `🟢 ... recovered` Telegram message — for disk, memory, cpu_load, cpu_temp, internet, and dns — all at once, on the very first cron run, even though nothing had actually failed.

This directly contradicts the tool's stated design goal (README: "no spam, no repeat alerts... First run: whatever's currently running/listening becomes the baseline silently"). That silent-baseline behavior *was* correctly implemented for ports/services (`sync_registry`'s `first_run` guard), but was never applied to the six scalar health checks that call `report()` directly.

**Why it matters:** every fresh install (or state-dir wipe) blasts 6 misleading "recovered" alerts, confusing anyone reading them literally (nothing had failed, so "recovered" is nonsensical), and undermines trust in the alerting the whole tool is built around.

**Suggested fix:** In `report()`, treat `prev == "UNKNOWN"` as "just establish baseline, don't alert" (only alert on `UNKNOWN → OK` don't-send, `UNKNOWN → FAIL` maybe do send since that's a real problem detected on first run, then any other transition alerts normally). This mirrors the pattern already used correctly in `sync_registry`.

### 2.3 A transient failure of `ss` or `systemctl` looks identical to "everything died" — false mass-FAIL storm
**File:** [health-monitor.sh:166-202](health-monitor.sh:166)

`PORTS_SEEN` and `SERVICES_SEEN` are populated by parsing the output of `ss -H -ltnp` and `systemctl list-units ...`, both run with `2>/dev/null` and no exit-code check. If either command fails for any reason on a given run — binary missing, transient permissions issue, DBus hiccup, systemd being restarted, `ss` timing out — the associative array comes back empty. `sync_registry` then sees every previously-known port/service as "no longer running" (line 146-152) and fires a `FAIL` alert for *every single tracked port and service*, indistinguishable from a real mass outage.

**Why it matters:** the one command failure this tool can't tell apart from "your entire server just died" is the command it uses to check whether your server died. A single flaky `systemctl` call turns into a pager-storm of false alarms, which trains the user to ignore alerts (the opposite of the tool's purpose).

**Suggested fix:** Check the exit status of `ss`/`systemctl` (or verify their output is non-empty when it's expected to be, e.g. skip the "disappeared" comparison entirely if the current-discovery step itself errored) before treating an empty result as "nothing is running." Log and skip the sync for that cycle instead of alerting.

---

## 3. Moderate issues

### 3.1 Telegram delivery failures are completely silent
**File:** [health-monitor.sh:56-65](health-monitor.sh:56)

`curl ... >/dev/null 2>&1` discards both output and exit status. If the token/chat ID is wrong, Telegram's API is down, or the network is briefly unreachable, the alert is simply lost — no retry, no local fallback log entry recording *that a send failed* (only `log()` calls elsewhere record what would have been sent, not whether it succeeded). Also, `send_telegram` only checks for the bot-token placeholder (line 58); a chat ID left as `PUT_YOUR_CHAT_ID_HERE` while the token is filled in will silently fail every send.
**Fix:** capture curl's exit code and HTTP response, log failures explicitly (`curl -sS -w '%{http_code}'`), and validate both token and chat ID placeholders before attempting a send.

### 3.2 No lock file — overlapping cron runs can corrupt shared state
**File:** whole script, cron entry in [setup.sh:33](setup.sh:33)

Cron fires every 5 minutes with no `flock`/PID-file guard. If a run hangs (slow `ping`/`curl`/DNS timeout — `ping -c1 -W3` plus `curl -m 10` plus a hung `ss`/`systemctl` could add up), the next scheduled run starts concurrently, and both processes read-modify-write the same `*.tsv` registries and `.state` files with no atomicity beyond a single `mv`. Worst case: interleaved writes drop or duplicate a tracked port/service line.
**Fix:** wrap the main body in `flock -n "$STATE_DIR/.lock" -c ... ` or exit early if a lock can't be acquired.

### 3.3 No log rotation
**File:** [health-monitor.sh:37](health-monitor.sh:37), [setup.sh:33](setup.sh:33)

`/var/log/health-monitor.log` and `/var/log/health-monitor-cron.log` both grow forever — no logrotate config is installed by `setup.sh`. Individually small per-line, but unbounded over months/years of 5-minute runs.
**Fix:** drop a `/etc/logrotate.d/health-monitor` config in `setup.sh`.

### 3.4 `--forget-port` / `--forget-service` don't validate input, and use regex `grep` against user-controlled values
**File:** [health-monitor.sh:87-107](health-monitor.sh:87)

`grep -v "^${port}\t"` / `"^${svc}\t"` treats the argument as a regex, not a literal string. A service name containing regex metacharacters (`.`, `*`, `+`, `[`) — plausible for a systemd unit like `foo.bar.service` → `foo.bar` — could over- or under-match when removing it from the registry. `--forget-port` also doesn't check the argument is numeric.
**Fix:** use `grep -vF` (fixed-string) instead of `grep -v`, and validate `--forget-port`'s argument is all-digits before using it.

### 3.5 No `.gitignore`, no separation between tracked code and local secrets/config
Related to 2.1 but broader: there's currently no mechanism at all to keep machine-specific values (tokens, thresholds someone tunes locally) out of what gets committed. Anyone following the README's own instructions ("edit the installed script and fill in your token") is editing the same file that's under version control, one `git add -A` away from repeating issue 2.1.
**Fix:** split config into a separate file that's gitignored (or at minimum document in the README: "never commit after filling in real values," and add a `.gitignore` as a guard rail even though the file lives in `/opt` post-install, not in the repo checkout, at runtime).

---

## 4. Minor / style issues

- **[health-monitor.sh:175](health-monitor.sh:175)** — process-name extraction (`grep -oP '(?<=\(\(")[^"]+'`) depends on GNU grep's PCRE support (`-P`). Fails silently (falls back to `"unknown"`) on systems with BusyBox or non-GNU grep. Not fatal, just loses process-name info; worth a comment noting the dependency, matching the `vcgencmd`/thermal-zone fallback pattern already used for temperature.
- **[health-monitor.sh:242-247](health-monitor.sh:242)** — CPU temp only ever reads `thermal_zone0`; on multi-zone hardware this may not be the CPU package. Fine for the stated EeePC target, but worth a one-line comment on the assumption (README already documents the general approach, just not this specific assumption).
- **[README.md](README.md)** — solid and clear; the "no spam" and "first run becomes baseline silently" claims should be updated once 2.2 is fixed, since right now the README describes intended behavior that the code doesn't fully deliver for the six scalar checks.
- **`set -uo pipefail`** without `-e` is a deliberate choice here (the script is built to keep going and report what it can rather than dying on the first non-zero exit) — worth a one-line comment stating that's intentional, so a future editor doesn't "fix" it by adding `-e` and changing behavior.
- No version pinning / no `shellcheck` run — trivial to add `shellcheck health-monitor.sh setup.sh` as a manual habit or a pre-commit hook given there's no CI.

---

## 5. Recommendations (ranked by impact vs. effort)

1. **Fix the report() UNKNOWN-state bug (2.2) and the ss/systemctl empty-result bug (2.3).** Both are small, localized code changes (a few lines each) that fix real correctness bugs undermining the tool's core promise ("alert only on real change"). Highest impact, lowest effort.
2. **Get the secret out of the tracked file (2.1) before your next commit.** Move to a gitignored config/env file; rotate the token since it already touched a file bound for a public repo. Small effort, prevents a hard-to-undo leak.
3. **Add a lock file (3.2) and log rotation (3.3).** Cheap, standard hardening for any cron-driven script that touches shared state and appends to logs forever.
4. **Fix `--forget-*` input handling (3.4).** Small, low-risk cleanup.
5. **Add a minimal self-check.** There's no test coverage at all (no tests exist, and there's no test framework given this is a shell script — reasonable for a project this size). Given the size of the bugs found above, a small `--self-test` mode or a couple of `bats`/plain-assert shell tests exercising `report()`'s state transitions (especially the UNKNOWN case) and `sync_registry`'s first-run/failure paths would have caught 2.2 and 2.3 directly. Worth adding after the fixes land, not before — write the test that would have caught each bug as you fix it.

---

*No code was modified as part of this review. Let me know which items you'd like acted on.*
