#!/usr/bin/env bash
# Test harness for `ccswitch usage`.
#
# Self-contained bash; no external test framework, no real network. A fake
# `curl` is placed early on PATH and answers purely from files an individual
# test case writes first -- keyed off the request URL (usage vs token
# endpoint) and, for the usage endpoint, the bearer token; for the token
# endpoint, the refresh_token in the POST body. This lets each case dial in
# exactly the HTTP status + body it wants without touching a real network.
set -uo pipefail
export CCSWITCH_AGY=""  # never run this machine's Antigravity CLI

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
TARGET="$REPO_DIR/ccswitch"

# ccswitch also reads ${CODEX_HOME:-$HOME/.codex}. HOME is sandboxed per case,
# but an exported CODEX_HOME would point every case at the developer's real
# Codex login, so drop it for the whole suite.
unset CODEX_HOME

FAIL_COUNT=0
PASS_COUNT=0

# Accumulates every byte of stdout+stderr across every case, so the security
# case can grep the whole suite for leaked secrets in one place.
ALL_OUTPUT_LOG="$(mktemp "${TMPDIR:-/tmp}/ccswitch-usage-test-alloutput.XXXXXX")"

# Accumulates every argv the stub curl was ever invoked with (see
# write_curl_stub's argv.log), across every case's own (short-lived,
# per-case) CURL_STUB_DIR. This is what proves tokens never travel as a
# literal curl argv argument -- the actual /proc/<pid>/cmdline exposure the
# --config / -d @file switch in ccswitch defends against.
ALL_ARGV_LOG="$(mktemp "${TMPDIR:-/tmp}/ccswitch-usage-test-allargv.XXXXXX")"

# One shared stub-curl bin dir for the whole suite; each case gets its own
# CURL_STUB_DIR (control dir) so cache/counter files never leak between cases.
STUB_BIN="$(mktemp -d "${TMPDIR:-/tmp}/ccswitch-usage-test-stubbin.XXXXXX")"

# Distinctive secrets planted in fixtures across every case below. None of
# these -- nor any other accessToken/refreshToken this suite ever writes --
# may appear in any captured output.
SECRET_TOKENS=(
  TOK_ACTIVE_5H80 TOK_OTHER_5H20 TOK_GOOD TOK_BAD TOK_C_OLD TOK_C_NEW
  TOK_D_OLD REFRESH_ACTIVE REFRESH_OTHER REFRESH_GOOD REFRESH_BAD
  REFRESH_C REFRESH_C_ROTATED REFRESH_D TOK_CACHE REFRESH_CACHE
  TOK_SWITCHA TOK_SWITCHB REFRESH_SWITCHA REFRESH_SWITCHB
  TOK_GARBAGE TOK_PARTNER REFRESH_GARBAGE REFRESH_PARTNER
  TOK_RATELIMIT REFRESH_RATELIMIT
  REFRESH_M_NEW REFRESH_M_OLD TOK_M
  TOK_ACT TOK_ACT_OLD REFRESH_ACT_LIVE REFRESH_ACT_SNAP TOK_NEW_L REFRESH_ROT_L TOK_NEW_S REFRESH_ROT_S
  TOK_CNT REFRESH_CNT
  REFRESH_LIVE_OTHER TOK_LIVE_OTHER
  REFRESH_MIRROR_GOOD TOK_MIRROR_GOOD
  REFRESH_BURN TOK_BURN_OLD TOK_BURN_NEW REFRESH_BURN_ROT
  REFRESH_LOCKED TOK_LOCKED_OLD TOK_LOCKED_NEW REFRESH_LOCKED_ROT
  REFRESH_SIGNAL_SECRET TOK_OLD
  REFRESH_NODE TOK_NODE_OLD
  REFRESH_SKEW TOK_SKEW_OLD TOK_SKEW_NEW REFRESH_SKEW_ROT
  REFRESH_P1 REFRESH_P2 REFRESH_P3 REFRESH_P4 REFRESH_P5 REFRESH_P6
  TOK_P1 TOK_P2 TOK_P3 TOK_P4 TOK_P5 TOK_P6
  REFRESH_S1 REFRESH_S2 TOK_S1_OLD TOK_S2_OLD
  REFRESH_SHARED_LIVE TOK_SHARED_OLD TOK_SHARED_NEW REFRESH_SHARED_ROT
  REFRESH_PEER TOK_PEER_OLD TOK_PEER_NEW REFRESH_PEER_ROT
)

pass() {
  echo "PASS: $1"
  PASS_COUNT=$((PASS_COUNT + 1))
}

fail() {
  echo "FAIL: $1"
  FAIL_COUNT=$((FAIL_COUNT + 1))
}

write_curl_stub() {
  cat >"$STUB_BIN/curl" <<'STUB'
#!/usr/bin/env bash
# Fake curl for ccswitch_usage_test.sh. Answers from files under
# $CURL_STUB_DIR, keyed by request URL + (bearer token | refresh_token).
# Mirrors the real curl invocations' `-w '\n%{http_code}'` convention:
# prints "<body>\n<status>" with no trailing newline after status.
#
# ccswitch keeps secrets OUT of argv (see fetch_usage_raw/refresh_token):
# the bearer token travels via a --config file, the refresh body via
# `-d @file`. This stub follows those same indirections rather than
# expecting the secret to be a literal argv string.
set -uo pipefail

url="" token="" body_data="" config_file="" prev=""
for a in "$@"; do
  if [[ "$prev" == "--config" ]]; then
    config_file="$a"
  fi
  if [[ "$prev" == "-d" ]]; then
    case "$a" in
      @*) body_data="$(cat "${a#@}" 2>/dev/null)" ;;
      *) body_data="$a" ;;
    esac
  fi
  case "$a" in
    http*) url="$a" ;;
  esac
  prev="$a"
done

if [[ -n "$config_file" ]]; then
  token="$(grep -o 'Authorization: Bearer [^"]*' "$config_file" 2>/dev/null | head -1)"
  token="${token#Authorization: Bearer }"
fi

: "${CURL_STUB_DIR:?CURL_STUB_DIR must be set for the curl stub}"
mkdir -p "$CURL_STUB_DIR/calls"

# Log every argv this stub was ever invoked with, so the suite can assert
# (from the OUTSIDE, on the real strings this process was launched with)
# that no secret ever traveled as a literal argv argument -- exactly the
# /proc/<pid>/cmdline exposure the --config / -d @file switch defends
# against. %q quotes each arg so embedded spaces/specials are visible as
# distinct tokens rather than merging together.
printf '%q ' "$0" "$@" >>"$CURL_STUB_DIR/calls/argv.log"
printf '\n' >>"$CURL_STUB_DIR/calls/argv.log"

respond_from() {
  local dir="$1" key="$2"
  local status body
  status="$(cat "$dir/${key}.status" 2>/dev/null)"
  body="$(cat "$dir/${key}.body" 2>/dev/null)"
  [[ -z "$status" ]] && status=500
  [[ -z "$body" ]] && body='{}'
  printf '%s\n%s' "$body" "$status"
}

if [[ "$url" == *"/api/oauth/usage" ]]; then
  echo x >>"$CURL_STUB_DIR/calls/usage_count"
  respond_from "$CURL_STUB_DIR/usage" "$token"
elif [[ "$url" == *"/oauth/token" ]]; then
  echo x >>"$CURL_STUB_DIR/calls/token_count"
  rt="$(printf '%s' "$body_data" | jq -r '.refresh_token // empty' 2>/dev/null)"
  respond_from "$CURL_STUB_DIR/token" "$rt"
else
  printf '{}\n500'
fi
STUB
  chmod +x "$STUB_BIN/curl"

  # Fake Node-refresh transport (ccswitch calls $CCSWITCH_REFRESH_CMD with
  # "<bodyfile> <url>"). Mirrors the curl stub's token branch: reads the
  # refresh_token from the body file, answers from $CURL_STUB_DIR/token,
  # logs argv (no secret -- only the file path travels as an arg), counts calls.
  cat >"$STUB_BIN/refresh-helper" <<'RSTUB'
#!/usr/bin/env bash
set -uo pipefail
bodyfile="$1"
: "${CURL_STUB_DIR:?CURL_STUB_DIR must be set for the refresh stub}"
mkdir -p "$CURL_STUB_DIR/calls"
printf '%q ' "$0" "$@" >>"$CURL_STUB_DIR/calls/argv.log"
printf '\n' >>"$CURL_STUB_DIR/calls/argv.log"
echo x >>"$CURL_STUB_DIR/calls/token_count"
rt="$(jq -r '.refresh_token // empty' "$bodyfile" 2>/dev/null)"
status="$(cat "$CURL_STUB_DIR/token/${rt}.status" 2>/dev/null)"
body="$(cat "$CURL_STUB_DIR/token/${rt}.body" 2>/dev/null)"
[[ -z "$status" ]] && status=500
[[ -z "$body" ]] && body='{}'
printf '%s\n%s' "$body" "$status"
RSTUB
  chmod +x "$STUB_BIN/refresh-helper"
}

new_home() {
  mktemp -d "${TMPDIR:-/tmp}/ccswitch-usage-test-home.XXXXXX"
}

new_ctl() {
  local ctl
  ctl="$(mktemp -d "${TMPDIR:-/tmp}/ccswitch-usage-test-ctl.XXXXXX")"
  mkdir -p "$ctl/usage" "$ctl/token" "$ctl/calls"
  # Create both counters empty so "zero calls" is a readable 0 rather than a
  # missing file. Without this, `wc -l` errors and every `|| echo 0` fallback
  # turns a broken counter into a silent pass -- see case17.
  : >"$ctl/calls/usage_count"
  : >"$ctl/calls/token_count"
  echo "$ctl"
}

usage_call_count() {
  wc -l <"$1/calls/usage_count"
}

token_call_count() {
  wc -l <"$1/calls/token_count"
}

# run_cc <home> <ctl> <stdin_text> <args...>
run_cc() {
  local home="$1" ctl="$2" stdin_text="$3"
  shift 3
  OUT="$(PATH="$STUB_BIN:$PATH" HOME="$home" CURL_STUB_DIR="$ctl" CCSWITCH_REFRESH_CMD="$STUB_BIN/refresh-helper" bash "$TARGET" usage "$@" <<<"$stdin_text" 2>&1)"
  EXIT_CODE=$?
  printf '%s\n' "$OUT" >>"$ALL_OUTPUT_LOG"
  cat "$ctl/calls/argv.log" >>"$ALL_ARGV_LOG" 2>/dev/null || true
}

# run_cc_json <home> <ctl> <args...> -> OUT = stdout only, ERR = stderr only.
# The stdin "acct_other" proves --json never reads the switch prompt.
run_cc_json() {
  local home="$1" ctl="$2" errf
  shift 2
  errf="$(mktemp "${TMPDIR:-/tmp}/ccswitch-usage-test-err.XXXXXX")"
  OUT="$(PATH="$STUB_BIN:$PATH" HOME="$home" CURL_STUB_DIR="$ctl" CCSWITCH_REFRESH_CMD="$STUB_BIN/refresh-helper" bash "$TARGET" usage --json "$@" <<<"acct_other" 2>"$errf")"
  EXIT_CODE=$?
  ERR="$(cat "$errf")"
  rm -f "$errf"
  printf '%s\n%s\n' "$OUT" "$ERR" >>"$ALL_OUTPUT_LOG"
  cat "$ctl/calls/argv.log" >>"$ALL_ARGV_LOG" 2>/dev/null || true
}

write_live_credentials() {
  local home="$1" refresh="$2" access="$3" expires_ms="$4"
  mkdir -p "$home/.claude"
  jq -cn --arg refresh "$refresh" --arg access "$access" --argjson exp "$expires_ms" \
    '{claudeAiOauth: {accessToken: $access, refreshToken: $refresh, expiresAt: $exp}}' \
    >"$home/.claude/.credentials.json"
  chmod 600 "$home/.claude/.credentials.json"
}

# write_claude_json <home> [account_uuid] -> the live .claude.json.
# Active-account detection is anchored on .oauthAccount.accountUuid (NOT
# refreshToken, which rotates), so any case that needs the '*' marker /
# is_active_account to fire must pass a uuid here that also appears in
# that account's oauthAccount.json snapshot (write_account_oauth below).
write_claude_json() {
  local home="$1" uuid="${2:-}"
  jq -cn --arg uuid "$uuid" '{oauthAccount: (if $uuid == "" then {} else {accountUuid: $uuid} end)}' \
    >"$home/.claude.json"
}

write_account_credentials() {
  local home="$1" label="$2" refresh="$3" access="$4" expires_ms="$5"
  mkdir -p "$home/.claude/accounts/$label"
  jq -cn --arg refresh "$refresh" --arg access "$access" --argjson exp "$expires_ms" \
    '{claudeAiOauth: {accessToken: $access, refreshToken: $refresh, expiresAt: $exp}}' \
    >"$home/.claude/accounts/$label/credentials.json"
  chmod 600 "$home/.claude/accounts/$label/credentials.json"
  chmod 700 "$home/.claude/accounts/$label"
}

# write_account_oauth <home> <label> <account_uuid> -> the saved
# oauthAccount.json snapshot cmd_save would normally produce. Only the
# accountUuid field matters for active-account detection.
write_account_oauth() {
  local home="$1" label="$2" uuid="$3"
  mkdir -p "$home/.claude/accounts/$label"
  jq -cn --arg uuid "$uuid" '{accountUuid: $uuid}' \
    >"$home/.claude/accounts/$label/oauthAccount.json"
  chmod 600 "$home/.claude/accounts/$label/oauthAccount.json"
}

set_usage_response() {
  local ctl="$1" token="$2" status="$3" body="$4"
  printf '%s' "$status" >"$ctl/usage/${token}.status"
  printf '%s' "$body" >"$ctl/usage/${token}.body"
}

set_token_response() {
  local ctl="$1" refresh="$2" status="$3" body="$4"
  printf '%s' "$status" >"$ctl/token/${refresh}.status"
  printf '%s' "$body" >"$ctl/token/${refresh}.body"
}

usage_body() {
  local five="$1" week="$2"
  local reset_epoch reset_iso
  reset_epoch=$(( $(date +%s) + 3600 ))
  reset_iso="$(date -u -d "@$reset_epoch" +"%Y-%m-%dT%H:%M:%S.000000+00:00")"
  jq -cn --argjson five "$five" --argjson week "$week" --arg reset "$reset_iso" \
    '{five_hour: {utilization: $five, resets_at: $reset}, seven_day: {utilization: $week, resets_at: $reset}}'
}

# usage_body_at <five> <week> <5h reset in secs> <weekly reset in secs> -> like
# usage_body, with its own reset time per window.
usage_body_at() {
  local now r5 r7
  now="$(date +%s)"
  r5="$(date -u -d "@$(( now + $3 ))" +"%Y-%m-%dT%H:%M:%S.000000+00:00")"
  r7="$(date -u -d "@$(( now + $4 ))" +"%Y-%m-%dT%H:%M:%S.000000+00:00")"
  jq -cn --argjson five "$1" --argjson week "$2" --arg r5 "$r5" --arg r7 "$r7" \
    '{five_hour: {utilization: $five, resets_at: $r5}, seven_day: {utilization: $week, resets_at: $r7}}'
}

# usage_body_5hnull <five> <week> -> like usage_body but five_hour.resets_at is
# null, exactly as the real API returns it when 5-hour usage is 0%. The weekly
# reset stays present. Used to prove such a row still renders (regression: it
# used to be discarded entirely).
usage_body_5hnull() {
  local five="$1" week="$2" reset_epoch reset_iso
  reset_epoch=$(( $(date +%s) + 7200 ))
  reset_iso="$(date -u -d "@$reset_epoch" +"%Y-%m-%dT%H:%M:%S.000000+00:00")"
  jq -cn --argjson five "$five" --argjson week "$week" --arg reset "$reset_iso" \
    '{five_hour: {utilization: $five, resets_at: null}, seven_day: {utilization: $week, resets_at: $reset}}'
}

# refresh_success_body <new_access> [new_refresh] -> a realistic refresh
# response: real refresh tokens rotate, so this always includes a
# refresh_token field (tests assert it gets persisted back).
refresh_success_body() {
  local new_access="$1" new_refresh="${2:-REFRESH_C_ROTATED}"
  jq -cn --arg at "$new_access" --arg rt "$new_refresh" \
    '{access_token: $at, expires_in: 28800, refresh_token: $rt, token_type: "Bearer"}'
}

future_ms() {
  echo $(( ($(date +%s) + 3600) * 1000 ))
}

file_mode() {
  stat -c '%a' "$1" 2>/dev/null
}

# wait_for_refresh_body <dir> -> echoes 1 if a refresh-body temp file appears
# under <dir> within the poll budget, 0 otherwise. Polls via `compgen -G`, a
# shell builtin (no fork per iteration), so the full cap is both fast AND
# generous: measured, the file normally appears within ~1000 iterations
# (~30ms); the 200000 cap gives ~200x headroom for a loaded/cold-cache CI box
# while still bounding the worst case (file never appears, e.g. a regression)
# to under two seconds -- contrast an equivalent loop around `find`, which
# forks a process every iteration and at this same iteration count could take
# minutes.
# Two patterns: the pre-fix layout wrote directly under $TMPDIR
# (ccswitch-refresh-body.*); the fixed layout nests it one level inside the
# process-scoped scratch dir (*/refresh-body.*). Checking both means this
# poll works whether or not the fix is in place yet.
wait_for_refresh_body() {
  local dir="$1" n=0 found=0
  while [[ "$n" -lt 200000 ]]; do
    if compgen -G "$dir"/ccswitch-refresh-body.* >/dev/null \
      || compgen -G "$dir"/*/refresh-body.* >/dev/null; then
      found=1
      break
    fi
    n=$((n + 1))
  done
  echo "$found"
}

# --- Case 17: the call counters themselves are trustworthy -------------------
# Assert that counter files are created up front and that a real call increments
# them correctly. This guards against two classes of regression:
# 1. If new_ctl stops creating the counter files, those files won't exist.
# 2. If the accessor functions (usage_call_count / token_call_count) gain a
#    fallback (e.g., `|| echo 0`), a missing file would be silently masked, and
#    case15/case16 would pass even if their "never-refresh" guarantees are broken.
# Both the file-existence check AND the value checks must pass for case17 to pass.
case17_counters_are_trustworthy() {
  local home ctl before_usage before_token after_usage
  home="$(new_home)"
  ctl="$(new_ctl)"

  # Assert that both counter files exist on disk (independent of accessor functions).
  local files_exist=1
  [[ -f "$ctl/calls/usage_count" ]] || files_exist=0
  [[ -f "$ctl/calls/token_count" ]] || files_exist=0

  before_usage="$(usage_call_count "$ctl" 2>/dev/null)"
  before_token="$(token_call_count "$ctl" 2>/dev/null)"

  write_claude_json "$home" "UUID_CNT"
  write_live_credentials "$home" "REFRESH_CNT" "TOK_CNT" "$(future_ms)"
  write_account_credentials "$home" "acct_cnt" "REFRESH_CNT" "TOK_CNT" "$(future_ms)"
  write_account_oauth "$home" "acct_cnt" "UUID_OTHER"
  set_usage_response "$ctl" "TOK_CNT" 200 "$(usage_body 10 20)"

  run_cc "$home" "$ctl" "" --no-switch --refresh

  after_usage="$(usage_call_count "$ctl" 2>/dev/null)"

  if [[ "$files_exist" -eq 1 ]] \
    && [[ "${before_usage//[[:space:]]/}" == "0" ]] \
    && [[ "${before_token//[[:space:]]/}" == "0" ]] \
    && [[ "${after_usage//[[:space:]]/}" == "1" ]]; then
    pass "case17 call counters read 0 before any call and increment on a real one"
  else
    fail "case17 counters untrustworthy (files_exist=$files_exist before_usage=$before_usage before_token=$before_token after_usage=$after_usage)"
  fi

  rm -rf "$home" "$ctl"
}

# --- Case 18: interrupting a refresh must not leave the token on disk -------
# refresh_token writes the POST body (refresh_token + client_id) to a temp file
# so the secret stays out of argv, then deletes it after the call returns. With
# no trap, a Ctrl-C or SIGTERM during the network call -- likely, since `usage`
# polls every account over the network -- left that file in $TMPDIR forever.
#
# Two distinct signal-delivery paths, both asserted below:
#
#   case18a (primary, faithful Ctrl-C simulation): a real Ctrl-C delivers
#   SIGINT to the entire foreground PROCESS GROUP, not just the shell -- so
#   the hung network-call child dies in the same instant as ccswitch itself.
#   This is the scenario the fix exists for. `set -m` job control is enabled
#   just long enough to background ccswitch as its own process-group leader
#   (macOS has no `setsid`, so this is the portable way to get a group of our
#   own), then `kill -TERM -"$pid"` (a NEGATIVE pid = the whole process
#   group) signals shell and child at once. The case verifies -- not just
#   assumes -- that the hung child is actually a member of that group before
#   signaling, and that the whole group is actually gone immediately after
#   (via `pgrep -g`, plus a wall-clock check that this took nowhere near the
#   stub's full hang duration): a survivor would mean this case was not
#   actually proving the Ctrl-C path.
#
#   case18b (secondary, cheap): `kill -TERM "$pid"` sent to ONLY ccswitch's
#   own pid (e.g. an external monitor or `kill <pid>`, NOT a terminal
#   Ctrl-C). bash defers a pending TERM trap until the current foreground
#   child exits when the signal targets just the shell's own pid, so cleanup
#   here only runs once the hung refresh transport returns on its own. That
#   used to be simulated with a 30s hang, which made the WHOLE SUITE take
#   ~33s on every push for a path that is not even the primary scenario the
#   fix targets. A 2s hang keeps this deferred-trap path covered for about
#   two seconds instead.
case18a_signal_process_group() {
  local home ctl tmphome slow pid found group_before group_after start end leftovers p n
  home="$(new_home)"
  ctl="$(new_ctl)"
  tmphome="$(mktemp -d "${TMPDIR:-/tmp}/ccswitch-usage-test-tmpdir.XXXXXX")"

  slow="$tmphome/slow-refresh"
  printf '#!/usr/bin/env bash\nexec sleep 2\n' >"$slow"
  chmod +x "$slow"

  write_claude_json "$home" "UUID_LIVE"
  write_live_credentials "$home" "REFRESH_LIVE" "TOK_LIVE" "$(future_ms)"
  # Non-active account (different uuid) with an EXPIRED token -> forces refresh.
  write_account_credentials "$home" "acct_sig" "REFRESH_SIGNAL_SECRET" "TOK_OLD" 1
  write_account_oauth "$home" "acct_sig" "UUID_OTHER"

  # set -m makes the backgrounded job its own process-group leader (its pgid
  # becomes its own pid), which is what lets -"$pid" below address the whole
  # group rather than just the one process.
  set -m
  TMPDIR="$tmphome" HOME="$home" CURL_STUB_DIR="$ctl" CCSWITCH_REFRESH_CMD="$slow" \
    bash "$TARGET" usage --no-switch >/dev/null 2>&1 &
  pid=$!
  set +m

  found="$(wait_for_refresh_body "$tmphome")"
  if [[ "$found" -eq 0 ]]; then
    fail "case18a refresh-body file never appeared under $tmphome within the poll budget; cannot exercise the signal path"
    kill -TERM -"$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
    rm -rf "$home" "$ctl" "$tmphome"
    return
  fi

  # Confirm, BEFORE signaling, that the hung refresh transport really has
  # joined this process group (a short bounded retry: the child is forked
  # just after the body file is written, so there is a brief window where
  # the file exists but the fork has not happened yet). Without this check,
  # a group-directed kill could "pass" without ever proving the group
  # actually had more than one member.
  group_before=0
  n=0
  while [[ "$n" -lt 50 ]]; do
    group_before="$(pgrep -g "$pid" 2>/dev/null | wc -l)"
    [[ "${group_before//[[:space:]]/}" -gt 1 ]] && break
    n=$((n + 1))
  done

  start="$(date +%s)"
  kill -TERM -"$pid" 2>/dev/null
  wait "$pid" 2>/dev/null
  end="$(date +%s)"

  group_after="$(pgrep -g "$pid" 2>/dev/null | wc -l)"

  # Regardless of pass/fail below, make sure nothing from this attempt
  # survives the case -- a regression here must not leak a live `sleep`
  # process into the rest of the suite.
  for p in $(pgrep -g "$pid" 2>/dev/null); do
    kill -9 "$p" 2>/dev/null
  done

  leftovers="$(grep -rl 'REFRESH_SIGNAL_SECRET' "$tmphome" 2>/dev/null)"

  if [[ "${group_before//[[:space:]]/}" -gt 1 ]] \
    && [[ "${group_after//[[:space:]]/}" -eq 0 ]] \
    && [[ $((end - start)) -lt 2 ]] \
    && [[ -z "$leftovers" ]]; then
    pass "case18a Ctrl-C-style process-group SIGTERM kills the hung child immediately (took $((end - start))s, well under the 2s stub hang) and leaves no token-bearing temp file"
  else
    fail "case18a process-group signal (group_before=$group_before group_after=$group_after elapsed=$((end - start))s leftovers=$leftovers)"
  fi

  rm -rf "$home" "$ctl" "$tmphome"
}

case18b_signal_single_pid_deferred() {
  local home ctl tmphome slow pid found leftovers
  home="$(new_home)"
  ctl="$(new_ctl)"
  tmphome="$(mktemp -d "${TMPDIR:-/tmp}/ccswitch-usage-test-tmpdir.XXXXXX")"

  slow="$tmphome/slow-refresh"
  printf '#!/usr/bin/env bash\nexec sleep 2\n' >"$slow"
  chmod +x "$slow"

  write_claude_json "$home" "UUID_LIVE"
  write_live_credentials "$home" "REFRESH_LIVE" "TOK_LIVE" "$(future_ms)"
  write_account_credentials "$home" "acct_sig" "REFRESH_SIGNAL_SECRET" "TOK_OLD" 1
  write_account_oauth "$home" "acct_sig" "UUID_OTHER"

  TMPDIR="$tmphome" HOME="$home" CURL_STUB_DIR="$ctl" CCSWITCH_REFRESH_CMD="$slow" \
    bash "$TARGET" usage --no-switch >/dev/null 2>&1 &
  pid=$!

  found="$(wait_for_refresh_body "$tmphome")"
  if [[ "$found" -eq 0 ]]; then
    fail "case18b refresh-body file never appeared under $tmphome within the poll budget; cannot exercise the signal path"
    kill -TERM "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
    rm -rf "$home" "$ctl" "$tmphome"
    return
  fi

  # No process group here -- signaling only ccswitch's own pid, exactly like
  # an external `kill <pid>` (not a terminal Ctrl-C). bash defers this TERM
  # until the hung foreground child (the 2s stub) returns on its own, so this
  # assertion legitimately costs ~2s -- that IS the deferred-trap behavior it
  # exists to cover.
  kill -TERM "$pid" 2>/dev/null
  wait "$pid" 2>/dev/null

  leftovers="$(grep -rl 'REFRESH_SIGNAL_SECRET' "$tmphome" 2>/dev/null)"

  if [[ -z "$leftovers" ]]; then
    pass "case18b external bare-PID SIGTERM (deferred-trap path) leaves no token-bearing temp file"
  else
    fail "case18b secret left on disk after bare-PID SIGTERM: $leftovers"
  fi

  rm -rf "$home" "$ctl" "$tmphome"
}

case18_no_secret_left_after_signal() {
  case18a_signal_process_group
  case18b_signal_single_pid_deferred
}

# --- Case 19: an unusable node is reported as such, not as "re-login" ------
# The built-in refresh transport uses fetch(), added in Node 18. On an older
# node the catch path returned status 000, attempt_refresh returned failure,
# and the row read "re-login" -- sending the user to re-authenticate an account
# that was fine. Warn once, on stderr, naming node.
case19_old_node_is_diagnosed() {
  local home ctl fakebin
  home="$(new_home)"
  ctl="$(new_ctl)"
  fakebin="$(mktemp -d "${TMPDIR:-/tmp}/ccswitch-usage-test-fakenode.XXXXXX")"

  # A node with no global fetch, i.e. anything older than 18.
  printf '#!/usr/bin/env bash\nexit 1\n' >"$fakebin/node"
  chmod +x "$fakebin/node"

  write_claude_json "$home" "UUID_LIVE"
  write_live_credentials "$home" "REFRESH_LIVE" "TOK_LIVE" "$(future_ms)"
  write_account_credentials "$home" "acct_node" "REFRESH_NODE" "TOK_NODE_OLD" 1
  write_account_oauth "$home" "acct_node" "UUID_OTHER"

  # No CCSWITCH_REFRESH_CMD here: this case is specifically about the built-in
  # node path, so the stub transport must be out of the picture.
  OUT="$(PATH="$fakebin:$STUB_BIN:$PATH" HOME="$home" CURL_STUB_DIR="$ctl" \
    bash "$TARGET" usage --no-switch 2>&1)"
  EXIT_CODE=$?
  printf '%s\n' "$OUT" >>"$ALL_OUTPUT_LOG"

  if [[ "$EXIT_CODE" -eq 0 ]] \
    && printf '%s' "$OUT" | grep -qi 'node' \
    && printf '%s' "$OUT" | grep -qi '18'; then
    pass "case19 an unusable node is named in a warning instead of blaming the account"
  else
    fail "case19 no node diagnostic (exit=$EXIT_CODE): $OUT"
  fi

  rm -rf "$home" "$ctl" "$fakebin"
}

# --- Case 20: a token expiring within the skew window is refreshed early ----
# is_token_expired had no margin, so a token with two seconds left counted as
# valid: the usage GET 401'd and the 401-retry path paid a second round trip to
# recover. Refresh proactively inside the skew window instead.
case20_clock_skew_margin() {
  local home ctl nearly tokcount
  home="$(new_home)"
  ctl="$(new_ctl)"
  # 30 seconds of life left -- inside the 60s skew window.
  nearly=$(( ($(date +%s) + 30) * 1000 ))

  write_claude_json "$home" "UUID_LIVE"
  write_live_credentials "$home" "REFRESH_LIVE" "TOK_LIVE" "$(future_ms)"
  write_account_credentials "$home" "acct_skew" "REFRESH_SKEW" "TOK_SKEW_OLD" "$nearly"
  write_account_oauth "$home" "acct_skew" "UUID_OTHER"
  set_token_response "$ctl" "REFRESH_SKEW" 200 "$(refresh_success_body TOK_SKEW_NEW REFRESH_SKEW_ROT)"
  set_usage_response "$ctl" "TOK_SKEW_NEW" 200 "$(usage_body 7 8)"

  run_cc "$home" "$ctl" "" --no-switch --refresh

  tokcount="$(token_call_count "$ctl")"

  if [[ "$EXIT_CODE" -eq 0 ]] \
    && [[ "${tokcount//[[:space:]]/}" == "1" ]] \
    && printf '%s' "$OUT" | grep -q '7%'; then
    pass "case20 a token expiring inside the skew window is refreshed before use"
  else
    fail "case20 no proactive refresh (exit=$EXIT_CODE tok=$tokcount): $OUT"
  fi

  rm -rf "$home" "$ctl"
}


# --- Case 21: many accounts poll concurrently, output stays deterministic ---
# The usage GET is the per-account round trip, so it fans out. Refreshes must
# NOT: the 429 backoff is a single shared file, and concurrent refreshers would
# each check it before any set it -- the re-login storm deb49e6 fixed. Assert
# the row order is stable (sorted by label, as the serial version produced) and
# that every account got exactly one usage call.
case21_parallel_usage_is_deterministic() {
  local home ctl i run1 run2 usagecount
  home="$(new_home)"
  ctl="$(new_ctl)"

  write_claude_json "$home" "UUID_LIVE"
  write_live_credentials "$home" "REFRESH_LIVE" "TOK_LIVE" "$(future_ms)"

  # Six healthy non-active accounts -> six parallel GETs, zero refreshes.
  for i in 1 2 3 4 5 6; do
    write_account_credentials "$home" "acct_p$i" "REFRESH_P$i" "TOK_P$i" "$(future_ms)"
    write_account_oauth "$home" "acct_p$i" "UUID_P$i"
    set_usage_response "$ctl" "TOK_P$i" 200 "$(usage_body "$i" "$((i * 2))")"
  done

  run_cc "$home" "$ctl" "" --no-switch --refresh
  run1="$(printf '%s' "$OUT" | sed 's/\x1b\[[0-9;]*m//g' | grep -o 'acct_p[0-9]' | tr '\n' ' ')"
  usagecount="$(usage_call_count "$ctl")"

  run_cc "$home" "$ctl" "" --no-switch --refresh
  run2="$(printf '%s' "$OUT" | sed 's/\x1b\[[0-9;]*m//g' | grep -o 'acct_p[0-9]' | tr '\n' ' ')"

  if [[ "$EXIT_CODE" -eq 0 ]] \
    && [[ "$run1" == "acct_p1 acct_p2 acct_p3 acct_p4 acct_p5 acct_p6 " ]] \
    && [[ "$run1" == "$run2" ]] \
    && [[ "${usagecount//[[:space:]]/}" == "6" ]] \
    && [[ "$(token_call_count "$ctl" | tr -d '[:space:]')" == "0" ]]; then
    pass "case21 six accounts poll concurrently: stable sorted order, one GET each, no refreshes"
  else
    fail "case21 parallel polling wrong (exit=$EXIT_CODE run1='$run1' run2='$run2' usage=$usagecount): $OUT"
  fi

  rm -rf "$home" "$ctl"
}

# --- Case 22: refreshes stay serial even when every account needs one -------
# Two expired accounts and a token endpoint that 429s: the FIRST refresh must
# set the shared backoff and the second must not call the endpoint at all. If
# refreshes ever go parallel this drops to two calls and the storm is back.
case22_refreshes_stay_serial() {
  local home ctl tokcount
  home="$(new_home)"
  ctl="$(new_ctl)"

  write_claude_json "$home" "UUID_LIVE"
  write_live_credentials "$home" "REFRESH_LIVE" "TOK_LIVE" "$(future_ms)"
  write_account_credentials "$home" "acct_s1" "REFRESH_S1" "TOK_S1_OLD" 1
  write_account_oauth "$home" "acct_s1" "UUID_S1"
  write_account_credentials "$home" "acct_s2" "REFRESH_S2" "TOK_S2_OLD" 1
  write_account_oauth "$home" "acct_s2" "UUID_S2"
  set_token_response "$ctl" "REFRESH_S1" 429 '{"error":"rate_limited"}'
  set_token_response "$ctl" "REFRESH_S2" 429 '{"error":"rate_limited"}'

  run_cc "$home" "$ctl" "" --no-switch --refresh
  tokcount="$(token_call_count "$ctl")"

  if [[ "$EXIT_CODE" -eq 0 ]] \
    && [[ "${tokcount//[[:space:]]/}" == "1" ]] \
    && [[ "$(printf '%s' "$OUT" | grep -c 'rate-limited')" -eq 2 ]]; then
    pass "case22 a 429 on the first refresh stops the second (backoff still honored)"
  else
    fail "case22 refresh storm regression (exit=$EXIT_CODE tok=$tokcount): $OUT"
  fi

  rm -rf "$home" "$ctl"
}

# Regression: is_active_account FAILS OPEN when ~/.claude.json carries no
# .oauthAccount.accountUuid, so every account -- including the one backing the
# running session -- read as non-active, and the non-active branch is the one
# that refreshes. ccswitch then rotated the LIVE session's refresh token, wrote
# the rotated value to the snapshot only, and left ~/.claude/.credentials.json
# holding a token the server had already consumed: a forced re-login.
#
# The gate is token equality, not identity, so it holds with no identity file at
# all. acct_peer is in the same run to prove the gate is narrow: an account that
# does NOT share the live refresh token must still refresh normally.
case23_identity_unknown_never_rotates_live_token() {
  local home ctl tokcount live_rt shared_rt peer_rt
  home="$(new_home)"
  ctl="$(new_ctl)"

  # No uuid: live_account_uuid comes back empty and identity is UNKNOWN.
  write_claude_json "$home"
  write_live_credentials "$home" "REFRESH_SHARED_LIVE" "TOK_SHARED_OLD" 1
  # The snapshot mirrors the live token -- exactly what mirror_live_to_snapshot
  # leaves behind on a healthy machine.
  write_account_credentials "$home" "acct_shared" "REFRESH_SHARED_LIVE" "TOK_SHARED_OLD" 1
  write_account_oauth "$home" "acct_shared" "UUID_SHARED"
  write_account_credentials "$home" "acct_peer" "REFRESH_PEER" "TOK_PEER_OLD" 1
  write_account_oauth "$home" "acct_peer" "UUID_PEER"

  # Both refreshes WOULD succeed. Only the peer's may be attempted.
  set_token_response "$ctl" "REFRESH_SHARED_LIVE" 200 "$(refresh_success_body TOK_SHARED_NEW REFRESH_SHARED_ROT)"
  set_token_response "$ctl" "REFRESH_PEER" 200 "$(refresh_success_body TOK_PEER_NEW REFRESH_PEER_ROT)"
  set_usage_response "$ctl" "TOK_SHARED_OLD" 200 "$(usage_body 30 40)"
  set_usage_response "$ctl" "TOK_PEER_NEW" 200 "$(usage_body 50 60)"

  run_cc "$home" "$ctl" "" --no-switch

  tokcount="$(token_call_count "$ctl")"
  live_rt="$(jq -r '.claudeAiOauth.refreshToken' "$home/.claude/.credentials.json" 2>/dev/null)"
  shared_rt="$(jq -r '.claudeAiOauth.refreshToken' "$home/.claude/accounts/acct_shared/credentials.json" 2>/dev/null)"
  peer_rt="$(jq -r '.claudeAiOauth.refreshToken' "$home/.claude/accounts/acct_peer/credentials.json" 2>/dev/null)"

  if [[ "$EXIT_CODE" -eq 0 ]] \
    && [[ "${tokcount//[[:space:]]/}" == "1" ]] \
    && [[ "$live_rt" == "REFRESH_SHARED_LIVE" ]] \
    && [[ "$shared_rt" == "REFRESH_SHARED_LIVE" ]] \
    && [[ "$peer_rt" == "REFRESH_PEER_ROT" ]]; then
    pass "case23 identity-unknown: the live session's refresh token is never rotated, peers still refresh"
  else
    fail "case23 (exit=$EXIT_CODE tok=$tokcount live_rt=$live_rt shared_rt=$shared_rt peer_rt=$peer_rt): $OUT"
  fi

  rm -rf "$home" "$ctl"
}

# Regression: mirror_live_to_snapshot used to check only that the files existed
# and the uuid matched, then cp the live file over the snapshot. Claude Code
# blanks $CREDENTIALS_FILE on a revoked grant or a logout, so that cp replaced a
# good saved refresh token with an empty one -- turning an account that only
# needed a re-login into one that could not be switched back to at all.
case24_blank_live_file_never_destroys_a_snapshot() {
  local home ctl snap_rt snap_at
  home="$(new_home)"
  ctl="$(new_ctl)"

  write_claude_json "$home" "UUID_MIRROR"
  # Exactly the logged-out shape: empty tokens, expiresAt 0.
  write_live_credentials "$home" "" "" 0
  write_account_credentials "$home" "acct_mirror" "REFRESH_MIRROR_GOOD" "TOK_MIRROR_GOOD" "$(future_ms)"
  write_account_oauth "$home" "acct_mirror" "UUID_MIRROR"
  set_usage_response "$ctl" "TOK_MIRROR_GOOD" 200 "$(usage_body 10 20)"

  run_cc "$home" "$ctl" "" --no-switch

  snap_rt="$(jq -r '.claudeAiOauth.refreshToken' "$home/.claude/accounts/acct_mirror/credentials.json" 2>/dev/null)"
  snap_at="$(jq -r '.claudeAiOauth.accessToken' "$home/.claude/accounts/acct_mirror/credentials.json" 2>/dev/null)"

  if [[ "$EXIT_CODE" -eq 0 ]] \
    && [[ "$snap_rt" == "REFRESH_MIRROR_GOOD" ]] \
    && [[ "$snap_at" == "TOK_MIRROR_GOOD" ]]; then
    pass "case24 a blanked live credentials file never overwrites a good snapshot"
  else
    fail "case24 mirror destroyed the snapshot (exit=$EXIT_CODE snap_rt=$snap_rt snap_at=$snap_at): $OUT"
  fi

  rm -rf "$home" "$ctl"
}

# Regression: attempt_refresh POSTs, THEN writes the result back. An interrupt
# or a failed write-back between those two left the snapshot holding a token the
# server had already rotated. The next run re-sent it, and a replayed single-use
# refresh token is read as token theft: the provider revokes the whole grant
# family. The in-flight marker records "POSTed, outcome unknown" so the next run
# retires the token instead of replaying it.
case25_unknown_outcome_token_is_retired_not_replayed() {
  local home ctl tokcount snap_rt
  home="$(new_home)"
  ctl="$(new_ctl)"

  write_claude_json "$home" "UUID_OTHER"
  write_live_credentials "$home" "REFRESH_LIVE_OTHER" "TOK_LIVE_OTHER" "$(future_ms)"
  write_account_credentials "$home" "acct_burn" "REFRESH_BURN" "TOK_BURN_OLD" 1
  write_account_oauth "$home" "acct_burn" "UUID_BURN"
  # A replay WOULD succeed against the stub -- the point is that it is never sent.
  set_token_response "$ctl" "REFRESH_BURN" 200 "$(refresh_success_body TOK_BURN_NEW REFRESH_BURN_ROT)"
  set_usage_response "$ctl" "TOK_BURN_NEW" 200 "$(usage_body 10 20)"
  # The marker a killed predecessor would have left behind.
  : >"$home/.claude/accounts/acct_burn/.refresh-inflight"

  run_cc "$home" "$ctl" "" --no-switch

  tokcount="$(token_call_count "$ctl")"
  snap_rt="$(jq -r '.claudeAiOauth.refreshToken' "$home/.claude/accounts/acct_burn/credentials.json" 2>/dev/null)"

  if [[ "$EXIT_CODE" -eq 0 ]] \
    && [[ "${tokcount//[[:space:]]/}" == "0" ]] \
    && [[ "$snap_rt" == "" ]] \
    && [[ ! -f "$home/.claude/accounts/acct_burn/.refresh-inflight" ]] \
    && printf '%s' "$OUT" | grep -q 're-login'; then
    pass "case25 a refresh with an unknown outcome is retired, never replayed"
  else
    fail "case25 (exit=$EXIT_CODE tok=$tokcount snap_rt=$snap_rt): $OUT"
  fi

  rm -rf "$home" "$ctl"
}

# Regression: nothing serialized two concurrent ccswitch runs, so a timer-driven
# poller overlapping a manual run had both read the same snapshot token and both
# POST it -- the second a replay by construction. A run that cannot take the
# single-flight lock must report the account as transiently unavailable and
# leave its token untouched, NOT declare it dead.
case26_lock_contention_is_transient_not_fatal() {
  local home ctl tokcount snap_rt
  home="$(new_home)"
  ctl="$(new_ctl)"

  write_claude_json "$home" "UUID_OTHER"
  write_live_credentials "$home" "REFRESH_LIVE_OTHER" "TOK_LIVE_OTHER" "$(future_ms)"
  write_account_credentials "$home" "acct_locked" "REFRESH_LOCKED" "TOK_LOCKED_OLD" 1
  write_account_oauth "$home" "acct_locked" "UUID_LOCKED"
  set_token_response "$ctl" "REFRESH_LOCKED" 200 "$(refresh_success_body TOK_LOCKED_NEW REFRESH_LOCKED_ROT)"

  # Hold the lock on behalf of a LIVE process, so the stale-lock reclaim path
  # correctly declines to steal it.
  mkdir -p "$home/.claude/accounts/.refresh-lock"
  echo "$$" >"$home/.claude/accounts/.refresh-lock/pid"

  OUT="$(PATH="$STUB_BIN:$PATH" HOME="$home" CURL_STUB_DIR="$ctl" \
    CCSWITCH_LOCK_WAIT_SECONDS=0 CCSWITCH_REFRESH_CMD="$STUB_BIN/refresh-helper" \
    bash "$TARGET" usage --no-switch 2>&1)"
  EXIT_CODE=$?
  printf '%s\n' "$OUT" >>"$ALL_OUTPUT_LOG"

  tokcount="$(token_call_count "$ctl")"
  snap_rt="$(jq -r '.claudeAiOauth.refreshToken' "$home/.claude/accounts/acct_locked/credentials.json" 2>/dev/null)"

  if [[ "$EXIT_CODE" -eq 0 ]] \
    && [[ "${tokcount//[[:space:]]/}" == "0" ]] \
    && [[ "$snap_rt" == "REFRESH_LOCKED" ]] \
    && [[ -d "$home/.claude/accounts/.refresh-lock" ]] \
    && printf '%s' "$OUT" | grep -q 'rate-limited' \
    && ! printf '%s' "$OUT" | grep -q 're-login'; then
    pass "case26 losing the refresh lock is transient: no POST, token intact, holder's lock kept"
  else
    fail "case26 (exit=$EXIT_CODE tok=$tokcount snap_rt=$snap_rt): $OUT"
  fi

  rm -rf "$home" "$ctl"
}

# --- Cases 27-32: usage --json ------------------------------------------------
case27_json_two_accounts() {
  local home ctl live_rt
  home="$(new_home)"
  ctl="$(new_ctl)"
  write_claude_json "$home" "UUID_ACTIVE"
  write_live_credentials "$home" "REFRESH_ACTIVE" "TOK_ACTIVE_5H80" "$(future_ms)"
  write_account_credentials "$home" "acct_active" "REFRESH_ACTIVE" "TOK_ACTIVE_5H80" "$(future_ms)"
  write_account_oauth "$home" "acct_active" "UUID_ACTIVE"
  write_account_credentials "$home" "acct_other" "REFRESH_OTHER" "TOK_OTHER_5H20" "$(future_ms)"
  write_account_oauth "$home" "acct_other" "UUID_OTHER"
  set_usage_response "$ctl" "TOK_ACTIVE_5H80" 200 "$(usage_body 80 50)"
  set_usage_response "$ctl" "TOK_OTHER_5H20" 200 "$(usage_body 20 10)"

  run_cc_json "$home" "$ctl"
  live_rt="$(jq -r '.claudeAiOauth.refreshToken' "$home/.claude/.credentials.json")"

  if [[ "$EXIT_CODE" -eq 0 ]] \
    && jq -e . <<<"$OUT" >/dev/null 2>&1 \
    && jq -e '.schema == 1 and .login_health == "known" and .login_health_reason == null
      and ([.accounts[].label] == ["acct_active","acct_other"])
      and ([.accounts[].active] == [true,false])
      and all(.accounts[]; .login == "ok" and .state == "ok")
      and .accounts[0].five_hour_pct == 80 and .accounts[1].seven_day_pct == 10
      and ((.accounts[0].fetched_at - now | fabs) < 10)
      and ((.accounts[0].five_hour_reset_epoch | type) == "number")' <<<"$OUT" >/dev/null \
    && ! printf '%s' "$OUT" | grep -q $'\x1b\[' \
    && ! printf '%s' "$OUT" | grep -q 'ACCOUNT' \
    && [[ "$live_rt" == "REFRESH_ACTIVE" ]]; then
    pass "case27 usage --json prints one JSON document, no table, no switch"
  else
    fail "case27 (exit=$EXIT_CODE live_rt=$live_rt): $OUT / $ERR"
  fi
  rm -rf "$home" "$ctl"
}

# Fable's own weekly limit (`limits`, kind weekly_scoped): a table column, the
# cache and --json. acct_none has no such entry: a dash, null, and its row stays.
case_fable() {
  local home ctl fable_iso fable_epoch fable_limits bad_limits jout
  home="$(new_home)"
  ctl="$(new_ctl)"
  fable_epoch=$(( $(date +%s) + 90000 ))
  fable_iso="$(date -u -d "@$fable_epoch" +"%Y-%m-%dT%H:%M:%S+00:00")"
  fable_limits="$(jq -cn --arg r "$fable_iso" '{limits: [
    {kind: "session", percent: 20, scope: null},
    {kind: "weekly_all", percent: 60, scope: null},
    {kind: "weekly_scoped", percent: 91, resets_at: $r, scope_key: "other", scope: {model: {display_name: "Other"}}},
    {kind: "weekly_scoped", percent: 57, resets_at: $r, scope: {model: {id: null, display_name: "Fable"}, surface: null}, scope_key: "fable"}]}')"
  bad_limits='{"limits": [null, 3, {"kind": "weekly_scoped", "scope": "x", "scope_key": "fable", "percent": "57"}]}'
  write_claude_json "$home" "UUID_FA"
  write_live_credentials "$home" "REFRESH_FA" "TOK_FA" "$(future_ms)"
  write_account_credentials "$home" "acct_fable" "REFRESH_FA" "TOK_FA" "$(future_ms)"
  write_account_oauth "$home" "acct_fable" "UUID_FA"
  write_account_credentials "$home" "acct_none" "REFRESH_FN" "TOK_FN" "$(future_ms)"
  set_usage_response "$ctl" "TOK_FA" 200 "$(usage_body 20 60 | jq -c --argjson l "$fable_limits" '. + $l')"
  set_usage_response "$ctl" "TOK_FN" 200 "$(usage_body 10 30 | jq -c --argjson l "$bad_limits" '. + $l')"

  run_cc_json "$home" "$ctl"
  jout="$OUT"
  run_cc "$home" "$ctl" "" --no-switch   # served from the cache
  if jq -e --argjson r "$fable_epoch" '.accounts[0].fable_pct == 57 and .accounts[0].fable_reset_epoch == $r
      and .accounts[1].fable_pct == null and .accounts[1].fable_reset_epoch == null
      and .accounts[1].state == "ok" and .accounts[1].seven_day_pct == 30' <<<"$jout" >/dev/null \
    && printf '%s' "$OUT" | grep -q 'WEEK .*FABLE(wk) .*RESET(5h)' \
    && printf '%s' "$OUT" | grep 'acct_fable' | grep -q ' 60%.* 57%' \
    && printf '%s' "$OUT" | grep 'acct_none' | grep -q ' 30%.*—'; then
    pass "case-fable Fable weekly limit in the table, the cache and --json; an account without one keeps its row"
  else
    fail "case-fable: $OUT / $jout"
  fi

  set_usage_response "$ctl" "TOK_FA" 200 "$(usage_body 20 60)"
  run_cc "$home" "$ctl" "" --no-switch --refresh
  if ! printf '%s' "$OUT" | grep -q FABLE \
    && [[ "$(jq -c '[has("fable_pct"), .fable_pct]' "$home/.claude/accounts/acct_fable/.usage-cache")" == "[true,null]" ]]; then
    pass "case-fable-none no account has the limit: no column, and the old number is cleared"
  else
    fail "case-fable-none: $OUT"
  fi
  rm -rf "$home" "$ctl"
}

case28_json_relogin_keeps_last_numbers() {
  local home ctl planted
  home="$(new_home)"
  ctl="$(new_ctl)"
  planted=$(( $(date +%s) - 1123200 ))
  write_claude_json "$home"
  write_account_credentials "$home" "acct_dead" "REFRESH_DEAD" "TOK_DEAD" 1
  jq -cn --argjson f "$planted" \
    '{fetched_at: $f, five_hour_pct: 5, seven_day_pct: 7, five_hour_reset_epoch: null, seven_day_reset_epoch: null, rate_limited_until: null}' \
    >"$home/.claude/accounts/acct_dead/.usage-cache"
  set_token_response "$ctl" "REFRESH_DEAD" 400 '{"error":"invalid_grant"}'

  run_cc_json "$home" "$ctl"

  if [[ "$EXIT_CODE" -eq 0 ]] \
    && jq -e --argjson p "$planted" '.accounts[0]
      | .login == "re-login" and .state == "relogin" and .fetched_at == $p and .five_hour_pct == 5' <<<"$OUT" >/dev/null 2>&1; then
    pass "case28 re-login row keeps its last numbers and fetched_at"
  else
    fail "case28 (exit=$EXIT_CODE): $OUT / $ERR"
  fi
  rm -rf "$home" "$ctl"
}

case28b_json_non_object_cache_keeps_account() {
  local home ctl
  home="$(new_home)"
  ctl="$(new_ctl)"
  write_claude_json "$home"
  write_account_credentials "$home" "acct_dead" "REFRESH_DEAD" "TOK_DEAD" 1
  printf '5' >"$home/.claude/accounts/acct_dead/.usage-cache"
  set_token_response "$ctl" "REFRESH_DEAD" 400 '{"error":"invalid_grant"}'

  run_cc_json "$home" "$ctl"

  if [[ "$EXIT_CODE" -eq 0 ]] \
    && jq -e '(.accounts | length) == 1 and .accounts[0].label == "acct_dead"
      and .accounts[0].five_hour_pct == null and .accounts[0].fetched_at == null' <<<"$OUT" >/dev/null 2>&1; then
    pass "case28b a non-object .usage-cache keeps the account with null numbers"
  else
    fail "case28b (exit=$EXIT_CODE): $OUT / $ERR"
  fi
  rm -rf "$home" "$ctl"
}

case29_json_no_accounts() {
  local home ctl
  home="$(new_home)"
  ctl="$(new_ctl)"
  write_claude_json "$home"
  mkdir -p "$home/.claude/accounts"
  run_cc_json "$home" "$ctl"
  if [[ "$EXIT_CODE" -eq 0 ]] \
    && jq -e '.schema == 1 and .accounts == [] and .login_health == "known"' <<<"$OUT" >/dev/null 2>&1; then
    pass "case29 no saved accounts -> empty accounts document"
  else
    fail "case29 (exit=$EXIT_CODE): $OUT / $ERR"
  fi
  rm -rf "$home" "$ctl"
}

# setup_expired_account <home> <ctl> -> one expired, non-active account.
setup_expired_account() {
  write_claude_json "$1"
  write_account_credentials "$1" "acct_exp" "REFRESH_EXP" "TOK_EXP_OLD" 1
  write_account_oauth "$1" "acct_exp" "UUID_EXP"
  set_token_response "$2" "REFRESH_EXP" 200 "$(refresh_success_body TOK_EXP_NEW REFRESH_EXP_ROT)"
}

case30_json_refresh_paused() {
  local home ctl
  home="$(new_home)"
  ctl="$(new_ctl)"
  setup_expired_account "$home" "$ctl"
  : >"$home/.claude/accounts/.no-refresh"
  run_cc_json "$home" "$ctl"
  if [[ "$EXIT_CODE" -eq 0 ]] \
    && jq -e '.login_health == "unknown" and .login_health_reason == "refresh-paused"
      and .accounts[0].login == "unknown" and .accounts[0].state == "wait"' <<<"$OUT" >/dev/null 2>&1; then
    pass "case30 paused refresh -> login_health unknown, refresh-paused"
  else
    fail "case30 (exit=$EXIT_CODE): $OUT / $ERR"
  fi
  rm -rf "$home" "$ctl"
}

case31_json_old_node() {
  local home ctl fakebin errf
  home="$(new_home)"
  ctl="$(new_ctl)"
  fakebin="$(mktemp -d "${TMPDIR:-/tmp}/ccswitch-usage-test-fakenode.XXXXXX")"
  printf '#!/usr/bin/env bash\nexit 1\n' >"$fakebin/node"
  chmod +x "$fakebin/node"
  setup_expired_account "$home" "$ctl"
  errf="$(mktemp "${TMPDIR:-/tmp}/ccswitch-usage-test-err.XXXXXX")"
  OUT="$(PATH="$fakebin:$STUB_BIN:$PATH" HOME="$home" CURL_STUB_DIR="$ctl" \
    bash "$TARGET" usage --json 2>"$errf")"
  EXIT_CODE=$?
  ERR="$(cat "$errf")"
  rm -f "$errf"
  printf '%s\n%s\n' "$OUT" "$ERR" >>"$ALL_OUTPUT_LOG"
  if [[ "$EXIT_CODE" -eq 0 ]] \
    && jq -e '.login_health == "unknown" and .login_health_reason == "node-too-old"
      and .accounts[0].login == "unknown"' <<<"$OUT" >/dev/null 2>&1 \
    && printf '%s' "$ERR" | grep -q 'node 18+'; then
    pass "case31 old node -> node-too-old, account login unknown, warning kept on stderr"
  else
    fail "case31 (exit=$EXIT_CODE): $OUT / $ERR"
  fi
  rm -rf "$home" "$ctl" "$fakebin"
}

case32_json_lock_busy() {
  local home ctl
  home="$(new_home)"
  ctl="$(new_ctl)"
  setup_expired_account "$home" "$ctl"
  mkdir -p "$home/.claude/accounts/.refresh-lock"
  echo "$$" >"$home/.claude/accounts/.refresh-lock/pid"
  CCSWITCH_LOCK_WAIT_SECONDS=0 run_cc_json "$home" "$ctl"
  if [[ "$EXIT_CODE" -eq 0 ]] \
    && jq -e '.login_health_reason == "refresh-lock-busy" and .accounts[0].login == "unknown"' <<<"$OUT" >/dev/null 2>&1; then
    pass "case32 busy refresh lock -> refresh-lock-busy, account login unknown"
  else
    fail "case32 (exit=$EXIT_CODE): $OUT / $ERR"
  fi
  rm -rf "$home" "$ctl"
}

# History file (.usage-history.jsonl): one line per live fetch only.
case29_history_live_fetch_appends_one_line() {
  local home ctl hist
  home="$(new_home)"
  ctl="$(new_ctl)"
  hist="$home/.claude/accounts/acct_hist/.usage-history.jsonl"
  write_claude_json "$home"
  write_account_credentials "$home" "acct_hist" "REFRESH_HIST" "TOK_HIST" "$(future_ms)"
  set_usage_response "$ctl" "TOK_HIST" 200 "$(usage_body 41 22)"

  run_cc "$home" "$ctl" "" --no-switch
  local after_live
  after_live="$(wc -l <"$hist" 2>/dev/null || echo -1)"
  run_cc "$home" "$ctl" "" --no-switch   # cache hit
  local after_hit
  after_hit="$(wc -l <"$hist" 2>/dev/null || echo -1)"

  if [[ "$EXIT_CODE" -eq 0 && "$after_live" -eq 1 && "$after_hit" -eq 1 ]] \
    && jq -e --argjson c "$(jq .fetched_at "$home/.claude/accounts/acct_hist/.usage-cache")" \
      '.t == $c and .p5 == 41 and .p7 == 22 and (.r5 | type) == "number" and (.r7 | type) == "number"' "$hist" >/dev/null 2>&1; then
    pass "hist live fetch appends exactly one history line; a cache hit appends none"
  else
    fail "case29 (live=$after_live hit=$after_hit): $(cat "$hist" 2>&1)"
  fi
  rm -rf "$home" "$ctl"
}

case29b_history_not_written_on_429() {
  local home ctl
  home="$(new_home)"
  ctl="$(new_ctl)"
  write_claude_json "$home"
  write_account_credentials "$home" "acct_hist" "REFRESH_HIST" "TOK_HIST" "$(future_ms)"
  set_usage_response "$ctl" "TOK_HIST" 429 '{"error":"rate limited"}'

  run_cc "$home" "$ctl" "" --no-switch

  if [[ "$EXIT_CODE" -eq 0 && ! -e "$home/.claude/accounts/acct_hist/.usage-history.jsonl" ]]; then
    pass "histb a 429 appends no history line"
  else
    fail "histb (exit=$EXIT_CODE): $OUT"
  fi
  rm -rf "$home" "$ctl"
}

case29c_history_trims_old_and_malformed_lines() {
  local home ctl hist now
  home="$(new_home)"
  ctl="$(new_ctl)"
  now="$(date +%s)"
  hist="$home/.claude/accounts/acct_hist/.usage-history.jsonl"
  write_claude_json "$home"
  write_account_credentials "$home" "acct_hist" "REFRESH_HIST" "TOK_HIST" "$(future_ms)"
  set_usage_response "$ctl" "TOK_HIST" 200 "$(usage_body 41 22)"
  {
    printf '{"t":%s,"p5":1,"p7":1,"r5":null,"r7":null}\n' "$((now - 32 * 86400))"
    printf 'not json\n'
    printf '{"t":%s,"p5":2,"p7":2,"r5":null,"r7":null}\n' "$((now - 29 * 86400))"
    printf '{"p5":3}\n'
  } >"$hist"

  run_cc "$home" "$ctl" "" --no-switch

  # Kept: the 29-day-old line and the new live line; the old, the garbage and
  # the t-less lines are gone.
  if [[ "$EXIT_CODE" -eq 0 && "$(wc -l <"$hist")" -eq 2 ]] \
    && [[ "$(jq -s -c '[.[].p5]' "$hist")" == "[2,41]" ]]; then
    pass "histc history trim drops lines older than 30 days and malformed lines"
  else
    fail "histc (exit=$EXIT_CODE): $(cat "$hist")"
  fi
  rm -rf "$home" "$ctl"
}

case29e_history_trims_only_a_day_past_the_cutoff() {
  local home ctl hist now
  home="$(new_home)"
  ctl="$(new_ctl)"
  now="$(date +%s)"
  hist="$home/.claude/accounts/acct_hist/.usage-history.jsonl"
  write_claude_json "$home"
  write_account_credentials "$home" "acct_hist" "REFRESH_HIST" "TOK_HIST" "$(future_ms)"
  set_usage_response "$ctl" "TOK_HIST" 200 "$(usage_body 41 22)"
  printf '{"t":%s,"p5":1,"p7":1,"r5":null,"r7":null}\n' "$((now - 30 * 86400 - 43200))" >"$hist"

  run_cc "$home" "$ctl" "" --no-switch

  # 30.5 days old: past the 30-day cutoff but not a day past it, so no rewrite
  # yet (the rewrite runs about once a day, not on every append).
  if [[ "$EXIT_CODE" -eq 0 && "$(jq -s -c '[.[].p5]' "$hist")" == "[1,41]" ]]; then
    pass "histe history rewrite waits until the oldest line is a day past 30 days"
  else
    fail "histe (exit=$EXIT_CODE): $(cat "$hist")"
  fi
  rm -rf "$home" "$ctl"
}

case29f_history_file_is_created_600() {
  local home ctl hist old_umask mode
  home="$(new_home)"
  ctl="$(new_ctl)"
  hist="$home/.claude/accounts/acct_hist/.usage-history.jsonl"
  write_claude_json "$home"
  write_account_credentials "$home" "acct_hist" "REFRESH_HIST" "TOK_HIST" "$(future_ms)"
  set_usage_response "$ctl" "TOK_HIST" 200 "$(usage_body 41 22)"

  # A permissive umask: the mode must come from ccswitch, not from the caller.
  old_umask="$(umask)"
  umask 022
  run_cc "$home" "$ctl" "" --no-switch
  umask "$old_umask"
  mode="$(file_mode "$hist")"

  if [[ "$EXIT_CODE" -eq 0 && "$mode" == "600" && "$(wc -l <"$hist")" -eq 1 ]]; then
    pass "histf a fresh history file is created mode 600"
  else
    fail "histf (exit=$EXIT_CODE mode=$mode): $(cat "$hist" 2>&1)"
  fi
  rm -rf "$home" "$ctl"
}

case29g_history_never_follows_a_symlink() {
  local home ctl hist target dangling
  home="$(new_home)"
  ctl="$(new_ctl)"
  hist="$home/.claude/accounts/acct_hist/.usage-history.jsonl"
  target="$home/elsewhere.txt"
  dangling="$home/not-there.txt"
  write_claude_json "$home"
  write_account_credentials "$home" "acct_hist" "REFRESH_HIST" "TOK_HIST" "$(future_ms)"
  set_usage_response "$ctl" "TOK_HIST" 200 "$(usage_body 41 22)"
  printf 'keep\n' >"$target"
  ln -s "$target" "$hist"

  run_cc "$home" "$ctl" "" --no-switch
  local kept_target still_link=0
  kept_target="$(cat "$target")"
  [[ -L "$hist" ]] && still_link=1
  rm -f "$hist"
  ln -s "$dangling" "$hist"
  rm -f "$home/.claude/accounts/acct_hist/.usage-cache"
  run_cc "$home" "$ctl" "" --no-switch

  if [[ "$EXIT_CODE" -eq 0 && "$kept_target" == "keep" && "$still_link" -eq 1 && ! -e "$dangling" ]] \
    && printf '%s' "$OUT" | grep -q '41%'; then
    pass "histg a symlink at the history path is never written through (nor a dangling one created)"
  else
    fail "histg (exit=$EXIT_CODE target=$kept_target link=$still_link dangling=$([[ -e $dangling ]] && echo made)): $OUT"
  fi
  rm -rf "$home" "$ctl"
}

case29d_history_write_failure_keeps_output() {
  local home ctl okhome okctl
  home="$(new_home)"
  ctl="$(new_ctl)"
  okhome="$(new_home)"
  okctl="$(new_ctl)"
  for h in "$home" "$okhome"; do
    write_claude_json "$h"
    write_account_credentials "$h" "acct_hist" "REFRESH_HIST" "TOK_HIST" "$(future_ms)"
  done
  set_usage_response "$ctl" "TOK_HIST" 200 "$(usage_body 41 22)"
  set_usage_response "$okctl" "TOK_HIST" 200 "$(usage_body 41 22)"
  # A directory where the history file belongs makes every write fail.
  mkdir "$home/.claude/accounts/acct_hist/.usage-history.jsonl"

  run_cc_json "$home" "$ctl"
  local bad_out="$OUT" bad_err="$ERR" bad_exit=$EXIT_CODE
  run_cc_json "$okhome" "$okctl"

  if [[ "$bad_exit" -eq 0 && -z "$bad_err" ]] \
    && [[ "$(jq -c '.accounts[0] | [.five_hour_pct, .seven_day_pct]' <<<"$bad_out")" == "$(jq -c '.accounts[0] | [.five_hour_pct, .seven_day_pct]' <<<"$OUT")" ]] \
    && jq -e '.accounts[0].five_hour_pct == 41' <<<"$bad_out" >/dev/null 2>&1; then
    pass "histd an unwritable history file leaves fetch output and stderr unchanged"
  else
    fail "histd (exit=$bad_exit): $bad_out / $bad_err"
  fi
  rm -rf "$home" "$ctl" "$okhome" "$okctl"
}

main() {
  if [[ ! -x "$TARGET" ]]; then
    echo "FAIL: target script not found or not executable: $TARGET"
    exit 1
  fi

  write_curl_stub

  # =========================================================================
  # Case 1: two saved accounts, both 200 -> table renders both, percentages
  # present, '*' on active, most-headroom marker on the lower-5h row.
  # =========================================================================
  {
    local home ctl
    home="$(new_home)"
    ctl="$(new_ctl)"

    write_claude_json "$home" "UUID_ACTIVE"
    write_live_credentials "$home" "REFRESH_ACTIVE" "TOK_ACTIVE_5H80" "$(future_ms)"
    write_account_credentials "$home" "acct_active" "REFRESH_ACTIVE" "TOK_ACTIVE_5H80" "$(future_ms)"
    write_account_oauth "$home" "acct_active" "UUID_ACTIVE"
    write_account_credentials "$home" "acct_other" "REFRESH_OTHER" "TOK_OTHER_5H20" "$(future_ms)"
    write_account_oauth "$home" "acct_other" "UUID_OTHER"

    set_usage_response "$ctl" "TOK_ACTIVE_5H80" 200 "$(usage_body 80 50)"
    set_usage_response "$ctl" "TOK_OTHER_5H20" 200 "$(usage_body 20 10)"

    run_cc "$home" "$ctl" "" --no-switch

    local active_line other_line
    active_line="$(printf '%s' "$OUT" | grep "acct_active")"
    other_line="$(printf '%s' "$OUT" | grep "acct_other")"

    if [[ "$EXIT_CODE" -eq 0 ]] \
      && printf '%s' "$active_line" | grep -q '\* acct_active' \
      && printf '%s' "$active_line" | grep -q '80%' \
      && printf '%s' "$other_line" | grep -q '20%' \
      && printf '%s' "$other_line" | grep -q 'resets soonest' \
      && ! printf '%s' "$active_line" | grep -q 'resets soonest'; then
      pass "case1 two accounts render, active marked, next marker on lower-5h row (same resets: lower load)"
    else
      fail "case1 (exit=$EXIT_CODE): $OUT"
    fi

    rm -rf "$home" "$ctl"
  }

  # =========================================================================
  # Case 2: one account non-2xx -> its row shows em-dash, the other renders.
  # =========================================================================
  {
    local home ctl
    home="$(new_home)"
    ctl="$(new_ctl)"

    write_claude_json "$home"
    write_account_credentials "$home" "acct_good" "REFRESH_GOOD" "TOK_GOOD" "$(future_ms)"
    write_account_credentials "$home" "acct_bad" "REFRESH_BAD" "TOK_BAD" "$(future_ms)"

    set_usage_response "$ctl" "TOK_GOOD" 200 "$(usage_body 33 44)"
    set_usage_response "$ctl" "TOK_BAD" 503 '{"error":"server error"}'

    run_cc "$home" "$ctl" "" --no-switch

    local good_line bad_line
    good_line="$(printf '%s' "$OUT" | grep "acct_good")"
    bad_line="$(printf '%s' "$OUT" | grep "acct_bad")"

    if [[ "$EXIT_CODE" -eq 0 ]] \
      && printf '%s' "$good_line" | grep -q '33%' \
      && printf '%s' "$bad_line" | grep -q $'\xe2\x80\x94'; then
      pass "case2 non-2xx row shows em-dash, other account still renders"
    else
      fail "case2 (exit=$EXIT_CODE): $OUT"
    fi

    rm -rf "$home" "$ctl"
  }

  # =========================================================================
  # Case 2b: HTTP 200 but a schema-mismatched body (parse_usage fails) -> that
  # account's row degrades to the dash placeholder, the other still renders.
  # =========================================================================
  {
    local home ctl
    home="$(new_home)"
    ctl="$(new_ctl)"

    write_claude_json "$home"
    write_account_credentials "$home" "acct_partner" "REFRESH_PARTNER" "TOK_PARTNER" "$(future_ms)"
    write_account_credentials "$home" "acct_garbage" "REFRESH_GARBAGE" "TOK_GARBAGE" "$(future_ms)"

    set_usage_response "$ctl" "TOK_PARTNER" 200 "$(usage_body 41 22)"
    set_usage_response "$ctl" "TOK_GARBAGE" 200 '{"garbage":true}'

    run_cc "$home" "$ctl" "" --no-switch

    local partner_line garbage_line
    partner_line="$(printf '%s' "$OUT" | grep "acct_partner")"
    garbage_line="$(printf '%s' "$OUT" | grep "acct_garbage")"

    if [[ "$EXIT_CODE" -eq 0 ]] \
      && printf '%s' "$partner_line" | grep -q '41%' \
      && printf '%s' "$garbage_line" | grep -q $'\xe2\x80\x94'; then
      pass "case2b 200-with-schema-mismatch degrades to dash, other account still renders"
    else
      fail "case2b (exit=$EXIT_CODE): $OUT"
    fi

    rm -rf "$home" "$ctl"
  }

  # =========================================================================
  # Case 2c: HTTP 429 -> row degrades to dash and the backoff is recorded;
  # a second call (even with --refresh) within the 120s window must not
  # re-hit the usage stub.
  # =========================================================================
  {
    local home ctl
    home="$(new_home)"
    ctl="$(new_ctl)"

    write_claude_json "$home"
    write_account_credentials "$home" "acct_ratelimit" "REFRESH_RATELIMIT" "TOK_RATELIMIT" "$(future_ms)"
    set_usage_response "$ctl" "TOK_RATELIMIT" 429 '{"error":"rate limited"}'

    run_cc "$home" "$ctl" "" --no-switch
    local count_after_first line_after_first
    count_after_first="$(usage_call_count "$ctl")"
    line_after_first="$(printf '%s' "$OUT" | grep "acct_ratelimit")"

    run_cc "$home" "$ctl" "" --refresh --no-switch
    local count_after_refresh
    count_after_refresh="$(usage_call_count "$ctl")"

    if [[ "$count_after_first" -eq 1 ]] \
      && printf '%s' "$line_after_first" | grep -q $'\xe2\x80\x94' \
      && [[ "$count_after_refresh" -eq 1 ]]; then
      pass "case2c 429 degrades to dash and records a backoff that even --refresh honors"
    else
      fail "case2c (count_after_first=$count_after_first count_after_refresh=$count_after_refresh): $OUT"
    fi

    rm -rf "$home" "$ctl"
  }

  # =========================================================================
  # Case 3: expired accessToken on a NON-active account + successful refresh ->
  # the rotated access + refresh_token are persisted back into the snapshot and
  # the row renders. (The active identity is deliberately different: ccswitch must
  # NEVER refresh the active account -- that is case16. accountUuid-anchored active
  # detection is covered by ccswitch_test case3b.)
  # =========================================================================
  {
    local home ctl
    home="$(new_home)"
    ctl="$(new_ctl)"

    write_claude_json "$home" "UUID_OTHER"
    # The live file must hold a DIFFERENT refresh token than acct_c's snapshot.
    # A non-active account is only genuinely refreshable if rotating its token
    # cannot invalidate the live session's -- see is_live_session_account. The
    # fixture used to reuse REFRESH_C for both, which described an account that
    # was non-active by uuid yet held the live session's own token: not a state
    # a real machine reaches, and the one state where refreshing is unsafe.
    write_live_credentials "$home" "REFRESH_LIVE_OTHER" "TOK_LIVE_OTHER" 1
    write_account_credentials "$home" "acct_c" "REFRESH_C" "TOK_C_OLD" 1
    write_account_oauth "$home" "acct_c" "UUID_C"

    set_token_response "$ctl" "REFRESH_C" 200 "$(refresh_success_body "TOK_C_NEW" "REFRESH_C_ROTATED")"
    set_usage_response "$ctl" "TOK_C_NEW" 200 "$(usage_body 15 5)"

    run_cc "$home" "$ctl" "" --no-switch

    local stored_access stored_refresh
    stored_access="$(jq -r '.claudeAiOauth.accessToken' "$home/.claude/accounts/acct_c/credentials.json" 2>/dev/null)"
    stored_refresh="$(jq -r '.claudeAiOauth.refreshToken' "$home/.claude/accounts/acct_c/credentials.json" 2>/dev/null)"
    local acct_c_line
    acct_c_line="$(printf '%s' "$OUT" | grep "acct_c")"

    if [[ "$EXIT_CODE" -eq 0 ]] \
      && [[ "$stored_access" == "TOK_C_NEW" ]] \
      && [[ "$stored_refresh" == "REFRESH_C_ROTATED" ]] \
      && printf '%s' "$acct_c_line" | grep -q '15%' \
      && printf '%s' "$acct_c_line" | grep -q 'acct_c'; then
      pass "case3 expired NON-active token refreshed: rotated access+refresh persisted, row renders"
    else
      fail "case3 (exit=$EXIT_CODE stored_access=$stored_access stored_refresh=$stored_refresh): $OUT"
    fi

    rm -rf "$home" "$ctl"
  }

  # =========================================================================
  # Case 4: refresh stub returns failure -> row shows "re-login".
  # =========================================================================
  {
    local home ctl
    home="$(new_home)"
    ctl="$(new_ctl)"

    write_claude_json "$home"
    write_account_credentials "$home" "acct_d" "REFRESH_D" "TOK_D_OLD" 1

    set_token_response "$ctl" "REFRESH_D" 401 '{"error":"invalid_grant"}'

    run_cc "$home" "$ctl" "" --no-switch

    local stored_access
    stored_access="$(jq -r '.claudeAiOauth.accessToken' "$home/.claude/accounts/acct_d/credentials.json" 2>/dev/null)"

    if [[ "$EXIT_CODE" -eq 0 ]] \
      && printf '%s' "$OUT" | grep -q 're-login' \
      && [[ "$stored_access" == "TOK_D_OLD" ]]; then
      pass "case4 refresh failure shows re-login, stored accessToken left untouched"
    else
      fail "case4 (exit=$EXIT_CODE stored_access=$stored_access): $OUT"
    fi

    rm -rf "$home" "$ctl"
  }

  # =========================================================================
  # Case 5: cache -- second call within TTL does not re-hit the usage stub;
  # --refresh bypasses the cache and does re-hit it.
  # =========================================================================
  {
    local home ctl
    home="$(new_home)"
    ctl="$(new_ctl)"

    write_claude_json "$home"
    write_account_credentials "$home" "acct_cache" "REFRESH_CACHE" "TOK_CACHE" "$(future_ms)"
    set_usage_response "$ctl" "TOK_CACHE" 200 "$(usage_body 42 24)"

    run_cc "$home" "$ctl" "" --no-switch
    local count_after_first
    count_after_first="$(usage_call_count "$ctl")"

    run_cc "$home" "$ctl" "" --no-switch
    local count_after_second
    count_after_second="$(usage_call_count "$ctl")"

    run_cc "$home" "$ctl" "" --refresh --no-switch
    local count_after_refresh
    count_after_refresh="$(usage_call_count "$ctl")"

    if [[ "$count_after_first" -eq 1 ]] \
      && [[ "$count_after_second" -eq 1 ]] \
      && [[ "$count_after_refresh" -eq 2 ]]; then
      pass "case5 cache TTL suppresses re-fetch, --refresh forces a re-fetch"
    else
      fail "case5 usage-call counts: first=$count_after_first second=$count_after_second refresh=$count_after_refresh"
    fi

    rm -rf "$home" "$ctl"
  }

  # =========================================================================
  # Case 6: --no-switch prints the table and never prompts.
  # =========================================================================
  {
    local home ctl
    home="$(new_home)"
    ctl="$(new_ctl)"

    write_claude_json "$home"
    write_account_credentials "$home" "acct_only" "REFRESH_CACHE2" "TOK_CACHE2" "$(future_ms)"
    set_usage_response "$ctl" "TOK_CACHE2" 200 "$(usage_body 5 5)"

    run_cc "$home" "$ctl" "" --no-switch

    if [[ "$EXIT_CODE" -eq 0 ]] && ! printf '%s' "$OUT" | grep -q "switch to which"; then
      pass "case6 --no-switch prints table without prompting"
    else
      fail "case6 (exit=$EXIT_CODE): $OUT"
    fi

    rm -rf "$home" "$ctl"
  }

  # =========================================================================
  # Bonus 7a/7b: the interactive prompt (no --no-switch) actually switches on
  # a valid label and safely no-ops on an invalid one.
  # =========================================================================
  {
    local home ctl
    home="$(new_home)"
    ctl="$(new_ctl)"

    write_claude_json "$home"
    write_live_credentials "$home" "REFRESH_SWITCHA" "TOK_SWITCHA" "$(future_ms)"
    write_account_credentials "$home" "switch_a" "REFRESH_SWITCHA" "TOK_SWITCHA" "$(future_ms)"
    write_account_credentials "$home" "switch_b" "REFRESH_SWITCHB" "TOK_SWITCHB" "$(future_ms)"
    set_usage_response "$ctl" "TOK_SWITCHA" 200 "$(usage_body 10 10)"
    set_usage_response "$ctl" "TOK_SWITCHB" 200 "$(usage_body 10 10)"

    run_cc "$home" "$ctl" "switch_b"
    local live_refresh_after
    live_refresh_after="$(jq -r '.claudeAiOauth.refreshToken' "$home/.claude/.credentials.json" 2>/dev/null)"

    if [[ "$EXIT_CODE" -eq 0 ]] && [[ "$live_refresh_after" == "REFRESH_SWITCHB" ]]; then
      pass "bonus7a prompt with valid label switches accounts"
    else
      fail "bonus7a (exit=$EXIT_CODE live_refresh=$live_refresh_after): $OUT"
    fi

    run_cc "$home" "$ctl" "not_a_real_label"
    local live_refresh_unchanged
    live_refresh_unchanged="$(jq -r '.claudeAiOauth.refreshToken' "$home/.claude/.credentials.json" 2>/dev/null)"

    if printf '%s' "$OUT" | grep -qi "error" && [[ "$live_refresh_unchanged" == "REFRESH_SWITCHB" ]]; then
      pass "bonus7b prompt with invalid label errors and changes nothing"
    else
      fail "bonus7b (exit=$EXIT_CODE live_refresh=$live_refresh_unchanged): $OUT"
    fi

    rm -rf "$home" "$ctl"
  }

  # =========================================================================
  # Case 10: a 200 body with five_hour.resets_at = null (5h usage 0%) still
  # renders the row -- weekly is valid and must show -- rather than being
  # discarded. RESET(wk) column present; the 5h reset cell shows the em dash.
  # =========================================================================
  {
    local home ctl
    home="$(new_home)"
    ctl="$(new_ctl)"

    write_claude_json "$home"
    write_account_credentials "$home" "acct_zero5h" "REFRESH_Z" "TOK_ZERO5H" "$(future_ms)"

    set_usage_response "$ctl" "TOK_ZERO5H" 200 "$(usage_body_5hnull 0 100)"

    run_cc "$home" "$ctl" "" --no-switch

    local zline
    zline="$(printf '%s' "$OUT" | grep 'acct_zero5h')"

    # A rendered meter always contains the track char '·'; a dashed-out row
    # never does -- so '·' proves the row rendered (ok state), not dashed.
    if [[ "$EXIT_CODE" -eq 0 ]] \
      && printf '%s' "$OUT" | grep -q 'RESET(wk)' \
      && printf '%s' "$zline" | grep -q '100%' \
      && printf '%s' "$zline" | grep -q '·' \
      && printf '%s' "$zline" | grep -q $'\xe2\x80\x94'; then
      pass "case10 null 5h reset still renders (weekly shown, RESET(wk) present, 5h reset dashed)"
    else
      fail "case10 (exit=$EXIT_CODE): $OUT"
    fi

    rm -rf "$home" "$ctl"
  }

  # =========================================================================
  # Case 11: "most headroom" accounts for BOTH limits. An account at 0% 5h but
  # 100% weekly has no real headroom and must NOT be flagged over an account
  # that is low on both.
  # =========================================================================
  {
    local home ctl
    home="$(new_home)"
    ctl="$(new_ctl)"

    write_claude_json "$home"
    write_account_credentials "$home" "acct_wkmax" "REFRESH_WM" "TOK_WM" "$(future_ms)"
    write_account_credentials "$home" "acct_free" "REFRESH_FR" "TOK_FR" "$(future_ms)"

    set_usage_response "$ctl" "TOK_WM" 200 "$(usage_body 0 100)"
    set_usage_response "$ctl" "TOK_FR" 200 "$(usage_body 5 10)"

    run_cc "$home" "$ctl" "" --no-switch

    local wmline frline
    wmline="$(printf '%s' "$OUT" | grep 'acct_wkmax')"
    frline="$(printf '%s' "$OUT" | grep 'acct_free')"

    if [[ "$EXIT_CODE" -eq 0 ]] \
      && printf '%s' "$frline" | grep -q 'resets soonest' \
      && ! printf '%s' "$wmline" | grep -q 'resets soonest'; then
      pass "case11 the next marker accounts for weekly too (100%-weekly account not flagged)"
    else
      fail "case11 (exit=$EXIT_CODE): $OUT"
    fi

    rm -rf "$home" "$ctl"
  }

  # =========================================================================
  # Case 12: a 401 on a NON-expired token triggers a refresh + retry. The
  # access token looks valid (future expiry) so the time-based refresh never
  # fires, but the server rejects it (401). The tool should refresh once and
  # retry: the row renders and the snapshot's access token is updated.
  # =========================================================================
  {
    local home ctl
    home="$(new_home)"
    ctl="$(new_ctl)"

    write_claude_json "$home"
    write_account_credentials "$home" "acct_stale" "REFRESH_STALE" "TOK_STALE" "$(future_ms)"

    set_usage_response "$ctl" "TOK_STALE" 401 '{"error":"unauthorized"}'
    set_token_response "$ctl" "REFRESH_STALE" 200 "$(refresh_success_body TOK_FRESH)"
    set_usage_response "$ctl" "TOK_FRESH" 200 "$(usage_body 30 40)"

    run_cc "$home" "$ctl" "" --no-switch

    local sline newtok
    sline="$(printf '%s' "$OUT" | grep 'acct_stale')"
    newtok="$(jq -r '.claudeAiOauth.accessToken' "$home/.claude/accounts/acct_stale/credentials.json" 2>/dev/null)"

    if [[ "$EXIT_CODE" -eq 0 ]] \
      && printf '%s' "$sline" | grep -q '30%' \
      && printf '%s' "$sline" | grep -q '40%' \
      && [[ "$newtok" == "TOK_FRESH" ]]; then
      pass "case12 401 on non-expired token refreshes + retries; row renders, snapshot token updated"
    else
      fail "case12 (exit=$EXIT_CODE newtok=$newtok): $OUT"
    fi

    rm -rf "$home" "$ctl"
  }

  # =========================================================================
  # Case 12b: a 401 whose refresh ALSO fails -> re-login (not a silent dash).
  # =========================================================================
  {
    local home ctl
    home="$(new_home)"
    ctl="$(new_ctl)"

    write_claude_json "$home"
    write_account_credentials "$home" "acct_dead" "REFRESH_DEAD" "TOK_DEAD" "$(future_ms)"

    set_usage_response "$ctl" "TOK_DEAD" 401 '{"error":"unauthorized"}'
    set_token_response "$ctl" "REFRESH_DEAD" 400 '{"error":"invalid_grant"}'

    run_cc "$home" "$ctl" "" --no-switch

    local dline
    dline="$(printf '%s' "$OUT" | grep 'acct_dead')"

    if [[ "$EXIT_CODE" -eq 0 ]] && printf '%s' "$dline" | grep -q 're-login'; then
      pass "case12b 401 with a failed refresh shows re-login"
    else
      fail "case12b (exit=$EXIT_CODE): $OUT"
    fi

    rm -rf "$home" "$ctl"
  }

  # =========================================================================
  # Case 13: a 429 from the refresh endpoint is transient, not fatal. An
  # expired token whose refresh is rate-limited must render "rate-limited"
  # (wait state), NEVER "re-login", and must not treat the account as dead.
  # =========================================================================
  {
    local home ctl expired_ms
    home="$(new_home)"
    ctl="$(new_ctl)"
    expired_ms=$(( ($(date +%s) - 3600) * 1000 ))

    write_claude_json "$home"
    write_account_credentials "$home" "acct_rl" "REFRESH_RL" "TOK_RL" "$expired_ms"

    set_token_response "$ctl" "REFRESH_RL" 429 '{"error":{"type":"rate_limit_error","message":"Rate limited"}}'

    run_cc "$home" "$ctl" "" --no-switch

    local rline
    rline="$(printf '%s' "$OUT" | grep 'acct_rl')"

    if [[ "$EXIT_CODE" -eq 0 ]] \
      && printf '%s' "$rline" | grep -q 'rate-limited' \
      && ! printf '%s' "$rline" | grep -q 're-login'; then
      pass "case13 refresh 429 renders 'rate-limited' (transient), not re-login"
    else
      fail "case13 (exit=$EXIT_CODE): $OUT"
    fi

    rm -rf "$home" "$ctl"
  }

  # =========================================================================
  # Case 14: refresh-pause flag stops refresh entirely. An expired token whose
  # refresh WOULD succeed must NOT call the token endpoint while paused, and
  # renders the wait state. Proves the safety switch makes no network refresh.
  # =========================================================================
  {
    local home ctl expired_ms tokcount
    home="$(new_home)"
    ctl="$(new_ctl)"
    expired_ms=$(( ($(date +%s) - 3600) * 1000 ))

    write_claude_json "$home"
    write_account_credentials "$home" "acct_paused" "REFRESH_PA" "TOK_PA" "$expired_ms"
    set_token_response "$ctl" "REFRESH_PA" 200 "$(refresh_success_body TOK_PA_NEW)" # would succeed if called

    mkdir -p "$home/.claude/accounts"
    : >"$home/.claude/accounts/.no-refresh"   # pause

    run_cc "$home" "$ctl" "" --no-switch

    local pline
    pline="$(printf '%s' "$OUT" | grep 'acct_paused')"
    tokcount="$(token_call_count "$ctl")"

    if [[ "$EXIT_CODE" -eq 0 ]] \
      && printf '%s' "$pline" | grep -q 'rate-limited' \
      && [[ "${tokcount//[[:space:]]/}" == "0" ]]; then
      pass "case14 refresh-pause: expired account not refreshed (no token call), shows wait state"
    else
      fail "case14 (exit=$EXIT_CODE tokcount=$tokcount): $OUT"
    fi

    rm -rf "$home" "$ctl"
  }

  # =========================================================================
  # Case 15: `usage` mirrors the ACTIVE account's live tokens into its snapshot.
  # Claude Code rotates the active account's refresh token in the live file on
  # its own schedule; keeping the snapshot in sync each poll is what stops the
  # account from showing a false "re-login" once you later switch away. Token
  # is non-expired so NO network refresh happens -- the only thing that can
  # change the snapshot here is the mirror.
  # =========================================================================
  {
    local home ctl snap_refresh
    home="$(new_home)"
    ctl="$(new_ctl)"

    write_claude_json "$home" "UUID_M"
    write_live_credentials "$home" "REFRESH_M_NEW" "TOK_M" "$(future_ms)"
    write_account_credentials "$home" "acct_m" "REFRESH_M_OLD" "TOK_M" "$(future_ms)"
    write_account_oauth "$home" "acct_m" "UUID_M"
    set_usage_response "$ctl" "TOK_M" 200 "$(usage_body 15 25)"

    run_cc "$home" "$ctl" "" --no-switch

    snap_refresh="$(jq -r '.claudeAiOauth.refreshToken' "$home/.claude/accounts/acct_m/credentials.json" 2>/dev/null)"
    if [[ "$EXIT_CODE" -eq 0 ]] \
      && printf '%s' "$OUT" | grep -q '\* acct_m' \
      && [[ "$snap_refresh" == "REFRESH_M_NEW" ]] \
      && [[ "$(file_mode "$home/.claude/accounts/acct_m/credentials.json")" == "600" ]]; then
      pass "case15 usage mirrors active account's rotated live token into its snapshot (mode 600)"
    else
      fail "case15 usage mirror (exit=$EXIT_CODE snap_refresh=$snap_refresh): $OUT"
    fi

    rm -rf "$home" "$ctl"
  }

  # =========================================================================
  # Case 16: NEVER refresh the ACTIVE account. Its live access token is expired
  # and a refresh WOULD succeed (stub 200 for both its live and snapshot refresh
  # tokens), but ccswitch must not call the token endpoint for the active account
  # -- doing so rotates the refresh token and desyncs the live file, expiring the
  # logged-in Claude Code. Assert: zero token calls; live refresh token untouched;
  # snapshot equals the mirrored live token (NOT a rotated value).
  # =========================================================================
  {
    local home ctl expired_ms tokcount live_rt snap_rt
    home="$(new_home)"
    ctl="$(new_ctl)"
    expired_ms=$(( ($(date +%s) - 3600) * 1000 ))

    write_claude_json "$home" "UUID_ACT"
    write_live_credentials "$home" "REFRESH_ACT_LIVE" "TOK_ACT" "$expired_ms"
    write_account_credentials "$home" "acct_act" "REFRESH_ACT_SNAP" "TOK_ACT_OLD" "$expired_ms"
    write_account_oauth "$home" "acct_act" "UUID_ACT"
    set_token_response "$ctl" "REFRESH_ACT_LIVE" 200 "$(refresh_success_body TOK_NEW_L REFRESH_ROT_L)"
    set_token_response "$ctl" "REFRESH_ACT_SNAP" 200 "$(refresh_success_body TOK_NEW_S REFRESH_ROT_S)"

    run_cc "$home" "$ctl" "" --no-switch

    tokcount="$(token_call_count "$ctl")"
    live_rt="$(jq -r '.claudeAiOauth.refreshToken' "$home/.claude/.credentials.json" 2>/dev/null)"
    snap_rt="$(jq -r '.claudeAiOauth.refreshToken' "$home/.claude/accounts/acct_act/credentials.json" 2>/dev/null)"

    if [[ "$EXIT_CODE" -eq 0 ]] \
      && printf '%s' "$OUT" | grep -q '\* acct_act' \
      && [[ "${tokcount//[[:space:]]/}" == "0" ]] \
      && [[ "$live_rt" == "REFRESH_ACT_LIVE" ]] \
      && [[ "$snap_rt" == "REFRESH_ACT_LIVE" ]]; then
      pass "case16 active account is never refreshed (no token call, live token intact)"
    else
      fail "case16 (exit=$EXIT_CODE tok=$tokcount live_rt=$live_rt snap_rt=$snap_rt): $OUT"
    fi

    rm -rf "$home" "$ctl"
  }

  case17_counters_are_trustworthy
  case18_no_secret_left_after_signal
  case19_old_node_is_diagnosed
  case20_clock_skew_margin
  case21_parallel_usage_is_deterministic
  case22_refreshes_stay_serial
  case23_identity_unknown_never_rotates_live_token
  case24_blank_live_file_never_destroys_a_snapshot
  case25_unknown_outcome_token_is_retired_not_replayed
  case26_lock_contention_is_transient_not_fatal
  case27_json_two_accounts
  case_fable
  case28_json_relogin_keeps_last_numbers
  case28b_json_non_object_cache_keeps_account
  case29_history_live_fetch_appends_one_line
  case29b_history_not_written_on_429
  case29c_history_trims_old_and_malformed_lines
  case29e_history_trims_only_a_day_past_the_cutoff
  case29f_history_file_is_created_600
  case29g_history_never_follows_a_symlink
  case29d_history_write_failure_keeps_output
  case29_json_no_accounts
  case30_json_refresh_paused
  case31_json_old_node
  case32_json_lock_busy

  # =========================================================================
  # Case 8 (security): none of the fake secret tokens ever appear in any
  # captured output across the whole suite. Runs LAST, after every other
  # case has had a chance to append to $ALL_OUTPUT_LOG: a scan positioned
  # earlier in main() would silently miss any case registered after it.
  # =========================================================================
  {
    local combined leaked=0 secret
    combined="$(cat "$ALL_OUTPUT_LOG")"
    for secret in "${SECRET_TOKENS[@]}"; do
      if printf '%s' "$combined" | grep -q "$secret"; then
        leaked=1
        echo "  leaked secret: $secret"
      fi
    done
    if [[ "$leaked" -eq 0 ]]; then
      pass "case8 no secret token ever appears in captured output"
    else
      fail "case8 SECURITY LEAK: a secret token appeared in output"
    fi
  }

  # =========================================================================
  # Case order: switch order. Default resetSoonest marks the account whose weekly
  # window resets soonest (B: 70%, 10 h), not the emptiest (A: 40%, 6 days);
  # a full account that resets sooner still (C) is never marked.
  # CCSWITCH_SWITCH_ORDER=mostHeadroom marks A, as before.
  # =========================================================================
  {
    local home ctl
    home="$(new_home)"
    ctl="$(new_ctl)"

    write_claude_json "$home"
    write_account_credentials "$home" "acct_a" "REFRESH_A" "TOK_A" "$(future_ms)"
    write_account_credentials "$home" "acct_b" "REFRESH_B" "TOK_B" "$(future_ms)"
    write_account_credentials "$home" "acct_c" "REFRESH_C" "TOK_C" "$(future_ms)"

    set_usage_response "$ctl" "TOK_A" 200 "$(usage_body_at 10 40 3600 $(( 6 * 86400 )))"
    set_usage_response "$ctl" "TOK_B" 200 "$(usage_body_at 20 70 3600 36000)"
    set_usage_response "$ctl" "TOK_C" 200 "$(usage_body_at 10 100 3600 600)"

    run_cc "$home" "$ctl" "" --no-switch --refresh
    local d_a d_b d_c
    d_a="$(printf '%s' "$OUT" | grep 'acct_a')"
    d_b="$(printf '%s' "$OUT" | grep 'acct_b')"
    d_c="$(printf '%s' "$OUT" | grep 'acct_c')"
    local def_out="$OUT"

    OUT="$(CCSWITCH_SWITCH_ORDER=mostHeadroom PATH="$STUB_BIN:$PATH" HOME="$home" CURL_STUB_DIR="$ctl" \
      CCSWITCH_REFRESH_CMD="$STUB_BIN/refresh-helper" bash "$TARGET" usage --no-switch --refresh 2>&1)"
    local h_a
    h_a="$(printf '%s' "$OUT" | grep 'acct_a')"

    if printf '%s' "$d_b" | grep -q '<- resets soonest' \
      && ! printf '%s' "$d_a" | grep -q '<-' \
      && ! printf '%s' "$d_c" | grep -q '<-' \
      && printf '%s' "$h_a" | grep -q '<- most headroom' \
      && [[ "$(printf '%s' "$OUT" | grep -c '<-')" == 1 ]]; then
      pass "case-order resetSoonest marks the soonest weekly reset under 100%; mostHeadroom keeps the old mark"
    else
      fail "case-order: default=[$def_out] headroom=[$OUT]"
    fi

    rm -rf "$home" "$ctl"
  }

  # =========================================================================
  # Case order-active: the active account is never marked, even when its
  # weekly window resets soonest; an account whose window has not started
  # (no reset times) or whose weekly reset has passed goes after one that has.
  # =========================================================================
  {
    local home ctl
    home="$(new_home)"
    ctl="$(new_ctl)"

    write_claude_json "$home" "UUID_ACTIVE"
    write_live_credentials "$home" "REFRESH_ACT" "TOK_ACT" "$(future_ms)"
    write_account_credentials "$home" "acct_active" "REFRESH_ACT" "TOK_ACT" "$(future_ms)"
    write_account_oauth "$home" "acct_active" "UUID_ACTIVE"
    write_account_credentials "$home" "acct_fresh" "REFRESH_FS" "TOK_FS" "$(future_ms)"
    write_account_credentials "$home" "acct_passed" "REFRESH_PS" "TOK_PS" "$(future_ms)"
    write_account_credentials "$home" "acct_started" "REFRESH_ST" "TOK_ST" "$(future_ms)"

    set_usage_response "$ctl" "TOK_ACT" 200 "$(usage_body_at 20 60 3600 600)"
    set_usage_response "$ctl" "TOK_FS" 200 '{"five_hour":{"utilization":0,"resets_at":null},"seven_day":{"utilization":0,"resets_at":null}}'
    set_usage_response "$ctl" "TOK_PS" 200 "$(usage_body_at 0 0 3600 -600)"
    set_usage_response "$ctl" "TOK_ST" 200 "$(usage_body_at 30 50 3600 $(( 5 * 86400 )))"

    run_cc "$home" "$ctl" "" --no-switch --refresh
    if printf '%s' "$OUT" | grep 'acct_started' | grep -q '<- resets soonest' \
      && [[ "$(printf '%s' "$OUT" | grep -c '<-')" == 1 ]]; then
      pass "case-order-active active never marked; not-started and passed resets go last"
    else
      fail "case-order-active: $OUT"
    fi

    rm -rf "$home" "$ctl"
  }

  # =========================================================================
  # Case 9 (security): none of the fake secret tokens ever appear as a
  # literal curl argv argument across the whole suite. This is the specific
  # property fetch_usage_raw's --config file and refresh_token's -d @file
  # exist to guarantee (argv is readable via /proc/<pid>/cmdline on a
  # shared host; the config/body FILE contents are not argv and are not
  # checked here -- only what curl was actually invoked with). Runs LAST for
  # the same reason as case8 above.
  # =========================================================================
  {
    local combined_argv leaked=0 secret
    combined_argv="$(cat "$ALL_ARGV_LOG")"
    for secret in "${SECRET_TOKENS[@]}"; do
      if printf '%s' "$combined_argv" | grep -q "$secret"; then
        leaked=1
        echo "  leaked secret in curl argv: $secret"
      fi
    done
    if [[ "$leaked" -eq 0 ]]; then
      pass "case9 no secret token ever appears in curl argv"
    else
      fail "case9 SECURITY LEAK: a secret token appeared in curl argv"
    fi
  }

  rm -rf "$STUB_BIN" "$ALL_OUTPUT_LOG" "$ALL_ARGV_LOG"

  echo
  echo "----------------------------------------"
  echo "Passed: $PASS_COUNT  Failed: $FAIL_COUNT"

  if [[ "$FAIL_COUNT" -gt 0 ]]; then
    exit 1
  fi
  exit 0
}

main "$@"
