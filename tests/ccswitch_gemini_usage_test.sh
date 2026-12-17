#!/usr/bin/env bash
# Tests for the read-only Gemini row in `ccswitch usage`, read through a fake
# `agy` (Antigravity CLI). Sandboxed HOME, no network, no real agy.
# fixtures/agy_usage_sample.json is built from public samples of
# `agy usage --json`; it was not captured from a live account. The signed-out
# answer (exit 1, the text on stderr) is agy 1.5.32's own.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TARGET="$SCRIPT_DIR/../ccswitch"
FIXTURE="$SCRIPT_DIR/fixtures/agy_usage_sample.json"
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/ccswitch-gemini-test.XXXXXX")"
trap 'rm -rf "$ROOT"' EXIT
PASS_COUNT=0 FAIL_COUNT=0
pass() { echo "PASS: $1"; PASS_COUNT=$((PASS_COUNT + 1)); }
fail() { echo "FAIL: $1"; FAIL_COUNT=$((FAIL_COUNT + 1)); }

mkdir -p "$ROOT/bin"
cat >"$ROOT/bin/curl" <<'STUB'
#!/usr/bin/env bash
printf '{"five_hour":{"utilization":10,"resets_at":null},"seven_day":{"utilization":20,"resets_at":null}}\n200'
STUB
# The fake agy: $CTL/version, $CTL/out (stdout), $CTL/err (stderr), $CTL/rc. It records its arguments and environment.
cat >"$ROOT/agy" <<'STUB'
#!/usr/bin/env bash
log=""; [[ "$1" == --log-file ]] && { log="$2"; shift 2; }
echo "$* log=$([[ "$log" == "$PWD"/* ]] && echo scratch || echo "$log") update=${AGY_CLI_DISABLE_AUTO_UPDATE:-} browser=${BROWSER:-} stdin=$(wc -c | tr -d ' ')" >>"$CTL/calls"
[[ "$1" == --version ]] && { cat "$CTL/version"; exit 0; }
[[ -f "$CTL/sleep" ]] && sleep "$(cat "$CTL/sleep")"
[[ -f "$CTL/child" ]] && { sleep "$(cat "$CTL/child")" & }
cat "$CTL/out" 2>/dev/null
cat "$CTL/err" >&2 2>/dev/null
exit "$(cat "$CTL/rc" 2>/dev/null || echo 0)"
STUB
chmod +x "$ROOT/bin/curl" "$ROOT/agy"

# new_env [accounts]: a fresh HOME (with one saved Claude account unless "none") and fake agy 1.5.32 with the sample.
new_env() {
  HOME_DIR="$(mktemp -d "$ROOT/home.XXXXXX")"
  CTL="$(mktemp -d "$ROOT/ctl.XXXXXX")"
  CACHE="$HOME_DIR/.claude/accounts/.gemini-usage-cache"
  AGY="$ROOT/agy"
  echo 1.5.32 >"$CTL/version"
  cp "$FIXTURE" "$CTL/out"
  : >"$CTL/calls"
  [[ "${1:-}" == none ]] && return
  local dir="$HOME_DIR/.claude/accounts/${1:-work}"
  mkdir -p "$dir"
  jq -cn --argjson e "$((($(date +%s) + 3600) * 1000))" \
    '{claudeAiOauth: {accessToken: "TOK", refreshToken: "RT", expiresAt: $e}}' >"$dir/credentials.json"
  echo '{"accountUuid":"U"}' >"$dir/oauthAccount.json"
}
cc() {  # cc <args...>: stdout to OUT, stderr to ERR, colours removed
  OUT="$(HOME="$HOME_DIR" CODEX_HOME="$HOME_DIR/.codex" PATH="$ROOT/bin:$PATH" CTL="$CTL" CCSWITCH_AGY="$AGY" \
    CCSWITCH_REFRESH_CMD=/bin/false bash "$TARGET" usage "$@" </dev/null 2>"$ROOT/err" | sed 's/\x1b\[[0-9;]*m//g')"
  ERR="$(cat "$ROOT/err")"
}
row() { grep -E '^  gemini ' <<<"$OUT"; }
gem() { jq -c '[.accounts[] | select(.provider == "gemini")]' <<<"$OUT"; }
usage_calls() { grep -c '^usage ' "$CTL/calls"; }

# 1. the sample: percent used (not left), the Gemini Models group only, its resets
new_env; cc --json
R5="$(date -d 2099-01-01T03:00:00Z +%s)"; R7="$(date -d 2099-01-03T00:00:00Z +%s)"
if jq -e --argjson r5 "$R5" --argjson r7 "$R7" '.[0] | .label == "gemini" and .state == "ok" and .active == false and .login == null
    and .five_hour_pct == 5 and .seven_day_pct == 13.7 and .five_hour_reset_epoch == $r5 and .seven_day_reset_epoch == $r7
    and ((.fetched_at - now | fabs) < 10)' <<<"$(gem)" >/dev/null && jq -e '.accounts[-1].provider == "gemini"' <<<"$OUT" >/dev/null; then
  pass "--json: percent used and resets of the Gemini Models group, last row"
else fail "--json sample: $OUT $ERR"; fi
if [[ "$(stat -c %a "$CACHE")" == 600 ]] && [[ "$(jq -c keys "$CACHE")" == '["fetched_at","five_hour_pct","five_hour_reset_epoch","seven_day_pct","seven_day_reset_epoch"]' ]]; then
  pass "the cache is mode 600 and holds numbers only"
else fail "cache: $(cat "$CACHE")"; fi

# 2. the table, served from that cache; --refresh asks again
cc --no-switch
A="$(usage_calls)"; ROW="$(row)"; LAST="$(tail -n1 <<<"$OUT")"
cc --no-switch --refresh
if [[ "$A" == 1 ]] && [[ "$(usage_calls)" == 2 ]] && grep -qE ' 5% .* 14% ' <<<"$ROW" && [[ "$LAST" == "$ROW" ]] && [[ "$ROW" != *"<-"* ]]; then
  pass "the table row comes last, uses the cache, and --refresh asks agy again"
else fail "table (calls=$A/$(usage_calls)): $OUT"; fi

# 3. how agy is run: no stdin, no self-update, no browser, log in the scratch dir
if [[ "$(LC_ALL=C sort -u "$CTL/calls")" == "$(printf '%s\n' '--version log=scratch update=true browser=false stdin=0' 'usage --json log=scratch update=true browser=false stdin=0')" ]]; then
  pass "agy runs with no stdin, no self-update, no browser and its log in our scratch dir"
else fail "agy calls: $(cat "$CTL/calls")"; fi

# 4. nothing to show: no row, exit 0, and no warning
no_row() {  # no_row <name>
  cc --json; local j; j="$(gem)"; local e1="$ERR"
  cc --no-switch
  if [[ "$j" == "[]" ]] && [[ -z "$(row)" ]] && grep -q work <<<"$OUT" && [[ "$e1$ERR" == "${WANT_ERR:-}" ]]; then pass "$1: no row"; else fail "$1: $j $OUT $e1$ERR"; fi
}
new_env; : >"$CTL/out"; echo 1 >"$CTL/rc"
echo 'Error: Please sign in to view account usage. Launch the CLI without arguments to sign in.' >"$CTL/err"; no_row "signed out"
new_env; AGY=""; no_row "CCSWITCH_AGY empty"
[[ ! -s "$CTL/calls" ]] && pass "CCSWITCH_AGY empty: agy is not run" || fail "agy ran: $(cat "$CTL/calls")"
new_env; AGY="$ROOT/missing"; no_row "agy missing"
new_env; echo "some other tool" >"$CTL/version"; no_row "a program that is not Antigravity's agy"

# 5. an agy before 1.5.22 is never asked for usage
new_env; echo 1.5.21 >"$CTL/version"; cc --no-switch
if [[ -z "$(row)" ]] && [[ "$(usage_calls)" == 0 ]] && [[ "$ERR" == "Warning: agy 1.5.21 cannot report usage; no Gemini row. Run: agy update" ]]; then
  pass "agy 1.5.21: one warning, and 'usage' is never sent to it"
else fail "old agy: $OUT $ERR $(cat "$CTL/calls")"; fi

# 6. failures: a dash row, and nothing cached
dash() {  # dash <name>
  cc --no-switch
  if grep -qE '^  gemini +— +— ' <<<"$OUT" && [[ ! -e "$CACHE" ]]; then pass "$1: dash row, not cached"; else fail "$1: $OUT $(cat "$CACHE" 2>/dev/null)"; fi
}
new_env; : >"$CTL/out"; echo 1 >"$CTL/rc"; echo "Error: network is unreachable" >"$CTL/err"; dash "a network error"
new_env; echo "not json" >"$CTL/out"; dash "output that is not JSON"
for f in '.status = "ERROR"' '.command.name = "models"' '.command.data.groups |= map(select(.name != "Gemini Models"))' \
  '.command.data.groups[].buckets[].disabled = true' 'del(.command.data.groups[].buckets[].remaining_fraction)' '.command.data.groups[].buckets[].window = "monthly"'; do
  new_env; jq "$f" "$FIXTURE" >"$CTL/out"; dash "$f"
done

# 7. odd but usable reports
new_env; jq '.command.data.groups[2].buckets |= [.[0] | .reset_time = "0001-01-01T00:00:00Z" | .remaining_fraction = 1]' "$FIXTURE" >"$CTL/out"; cc --json
if jq -e '.[0] | .five_hour_pct == null and .seven_day_pct == 0 and .seven_day_reset_epoch == null and .state == "ok"' <<<"$(gem)" >/dev/null; then
  pass "a missing 5h window is null; a window that has not started has no reset"
else fail "odd report: $OUT"; fi

# 8. signed out after a good fetch: the last numbers stay, marked no-login
new_env; cc --json; echo 1 >"$CTL/rc"; echo "Error: Please sign in" >"$CTL/err"; : >"$CTL/out"; cc --json --refresh
if jq -e '.[0] | .state == "no-login" and .five_hour_pct == 5' <<<"$(gem)" >/dev/null; then
  pass "signed out later: --json keeps the last numbers as no-login"
else fail "no-login: $OUT"; fi

# 9. no saved Claude account: --json still has the row
new_env none; cc --json
[[ "$(jq -c '[.accounts[].provider]' <<<"$OUT")" == '["gemini"]' ]] && pass "--json with no saved Claude account has the row" || fail "no accounts: $OUT $ERR"

# 10. a Claude account labelled gemini keeps its own row
new_env gemini; cc --no-switch
if [[ "$(row | wc -l)" == 2 ]] && [[ "$(grep -c -- '<- ' <<<"$OUT")" == 1 ]] && row | head -n1 | grep -q ' 10% .*<- '; then
  pass "a Claude account labelled gemini: only its own row is marked as next"
else fail "label collision: $OUT"; fi

# 11. a hung agy is stopped (a copy of ccswitch with a 1 s limit)
new_env; echo 30 >"$CTL/sleep"
sed 's/^GEMINI_USAGE_MAX_TIME_SECONDS=.*/GEMINI_USAGE_MAX_TIME_SECONDS=1/' "$TARGET" >"$ROOT/ccswitch-fast"
T0="$(date +%s)"; TARGET="$ROOT/ccswitch-fast"; dash "a hung agy"
(( $(date +%s) - T0 < 15 )) && pass "a hung agy is stopped at the time limit" || fail "hung agy took $(( $(date +%s) - T0 )) s"

TARGET="$SCRIPT_DIR/../ccswitch"

# 12. a child that agy leaves running does not hold the run
new_env; echo 12 >"$CTL/child"; T0="$(date +%s)"; cc --json
if (( $(date +%s) - T0 < 8 )) && jq -e '.[0].five_hour_pct == 5' <<<"$(gem)" >/dev/null; then
  pass "a background child of agy does not hold the run"
else fail "agy child: took $(( $(date +%s) - T0 )) s: $OUT"; fi

# 13. turned off after a good fetch: the row goes from --json and the sidebar's cache file too
new_env; cc --json; AGY=""; cc --json
[[ "$(gem)" == "[]" ]] && [[ ! -e "$CACHE" ]] && pass "CCSWITCH_AGY empty after a good fetch removes the row and its cache" || fail "off after fetch: $OUT"

# 14. a relative path works, although agy runs in another folder
new_env; AGY=./agy; cd "$ROOT" || exit 1; cc --json
jq -e '.[0].five_hour_pct == 5' <<<"$(gem)" >/dev/null && pass "a relative CCSWITCH_AGY works" || fail "relative path: $OUT"

echo "----------------------------------------"
echo "Passed: $PASS_COUNT  Failed: $FAIL_COUNT"
[[ "$FAIL_COUNT" -eq 0 ]]
