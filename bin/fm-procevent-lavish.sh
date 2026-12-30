#!/usr/bin/env bash
# Lavish adapter for the generic process-to-event runner.
#
# Usage:
#   fm-procevent-lavish.sh arm <artifact.html>
#   fm-procevent-lavish.sh classify <result-file>
#   fm-procevent-lavish.sh terminal <result-file>
#   fm-procevent-lavish.sh source-id <artifact.html>
#   fm-procevent-lavish.sh retire <artifact.html>
#   fm-procevent-lavish.sh poll <artifact.html>
#   fm-procevent-lavish.sh reply <artifact.html> <sequence> <text>
#   fm-procevent-lavish.sh restart <result-file>
#
# classify   Print the lifecycle state a handler should act on: feedback, ended,
#            waiting, missing, or unknown.
# poll       The registered listener command `arm` publishes, not a command to
#            run in a conversational turn. It runs the published blocking poll
#            and prints its response verbatim, absorbing only the one exact
#            transient interruption described below. As it starts, it also
#            delivers any reply still queued for this board (see REPLIES).
# reply      Show <text> in the board's Conversation panel as the answer to the
#            captured result <sequence>. Prints `delivered: <reply-id>` once,
#            `already-delivered: <reply-id>` on every repeat of the same
#            sequence and text, and `queued: <reply-id>` when no Lavish server
#            answered, in which case the board's next listener delivers it.
#            Prints `uncertain: <reply-id>` and exits 1 when the send's outcome
#            cannot be known; such a reply is never sent again automatically.
#            Exits 1 with the reply still queued when Lavish has no session for
#            the board. It never polls, so it can never race the listener.
# restart    Exit 0 when the runner should start this source again at once after
#            the captured result: real non-final feedback, so the board is never
#            left without a listener between messages. Any other result leaves
#            the restart to reconcile's ordinary cycle, which bounds how fast an
#            erroring source can repeat. This is the generic runner's restart
#            seam (bin/fm-procevent.sh header).
# terminal   Exit 0 when the captured result means this Lavish source will never
#            produce another result, so the runner may retire it; any other exit
#            keeps it armed. This is the generic adapter contract bin/fm-procevent.sh
#            calls, and the only place Lavish's notion of "ended" is decided.
#
# REPLIES, owned here and nowhere else. The published `lavish-axi poll
# --agent-reply` is one POST of {"text": ...} to the server's
# /api/<session-key>/agent-reply route followed by an ordinary poll. Running a
# second poll beside the registered listener would race it for destructively
# cleared feedback, so `reply` sends that same POST alone, to the same server
# address the CLI resolves (LAVISH_AXI_HOST and LAVISH_AXI_PORT, default
# 127.0.0.1:4387), and never polls. Each reply is first recorded durably at mode
# 0600 under state/lavish-replies/<source-id>/, keyed by the answered sequence
# plus a digest of the text, and every send for one board is serialized by one
# lock, so a repeated or concurrent request for the same reply sends nothing
# more. A send is marked in flight before it starts and delivered only after the
# server answers {"status":"sent"}; a refused connection leaves the reply queued
# for the board's next listener, which delivers queued replies in recorded order
# as it starts, and a send interrupted or answered ambiguously becomes
# uncertain and is never repeated, because a duplicate on the captain's board is
# worse than a reported gap. FM_LAVISH_REPLY_TIMEOUT bounds one send in whole
# seconds from 1 to 60 (default 10).
#
# This adapter is deliberately thin. It owns only what is specific to Lavish:
# canonical source identity, the argv for the currently published poll command,
# and how to read a completed result. Ownership, durable capture, publication,
# and restart recovery all belong to bin/fm-procevent.sh.
#
# It wraps ONLY the currently published interface, verified against 0.1.45:
#   Usage: lavish-axi poll <html-file> [--agent-reply "..."]
# and that command "long-polls indefinitely" server-side. The adapter therefore
# runs the plain blocking form with no timeout flag, so results arrive as real
# server-side events. It adds no periodic discovery, no timer fallback, and no
# dependency on any unreleased capability. Its only other Lavish dependency is
# the one request that published `--agent-reply` flag sends (REPLIES above),
# verified against 0.1.52 by tests/fm-procevent-lavish-live-e2e.test.sh.
#
# BOUNDED QUIET RETRY, owned here and nowhere else. A live listener can be cut
# short by the server with exactly this two-line response while the session's
# marks remain available:
#
#   error: Lavish Editor poll response was interrupted
#   code: SERVER_ERROR
#
# That is an internal retry, not news, so registering the raw poll made the
# generic runner capture it and wake the whole fleet. `poll` therefore re-runs
# the published poll up to POLL_RETRY_LIMIT times for that exact response, with
# POLL_RETRY_DELAY_DEFAULT seconds between attempts. The match is exact and
# deliberately narrow: real feedback, ended and missing sessions, any other
# SERVER_ERROR, and the same interruption still standing after the bound is
# spent are all printed straight through and captured normally. The retry is a
# Lavish fact, so the generic runner in bin/fm-procevent.sh stays
# adapter-agnostic and learns nothing about it.
#
# LOSS LIMITATION, stated plainly. The published poll destructively clears
# feedback before returning it. A result lost after that clearing and before the
# runner reads the process output is unrecoverable, and no Firstmate wrapper can
# close that source-side handoff window. Never describe this path as
# at-least-once, no-loss, or lossless. The only durability this proves is the
# runner's own: output that reached the runner is stored before it is announced.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"

# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-procevent-lib.sh
. "$SCRIPT_DIR/fm-procevent-lib.sh"

die() { printf 'error: %s\n' "$1" >&2; exit 1; }
usage() { sed -n '2,95p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 2; }

# Canonical identity is physical, not the path string: Lavish itself keys a
# session on the realpath of the artifact, so two names for one file are one
# source and must never become two owners.
cmd_source_id() {
  local artifact=${1-} real
  [ -n "$artifact" ] || usage
  case "$artifact" in *$'\n'*) die "artifact paths cannot contain newlines" ;; esac
  real=$(perl -MCwd=realpath -e '$p = realpath($ARGV[0]); defined($p) or exit 1; print "$p\n"' "$artifact" 2>/dev/null) \
    || die "cannot resolve the artifact path: $artifact"
  [ -f "$real" ] || die "artifact does not exist: $artifact"
  if command -v shasum >/dev/null 2>&1; then
    printf 'lavish-%s\n' "$(printf '%s' "$real" | shasum -a 256 | awk '{print substr($1,1,16)}')"
  else
    printf 'lavish-%s\n' "$(printf '%s' "$real" | sha256sum | awk '{print substr($1,1,16)}')"
  fi
}

cmd_arm() {
  local artifact=${1-} id real
  [ -n "$artifact" ] || usage
  command -v lavish-axi >/dev/null 2>&1 || die "lavish-axi is not installed"
  poll_retry_delay >/dev/null
  id=$(cmd_source_id "$artifact") || exit 1
  real=$(perl -MCwd=realpath -e '$p = realpath($ARGV[0]); defined($p) or exit 1; print "$p\n"' "$artifact" 2>/dev/null) \
    || die "cannot resolve the artifact path: $artifact"
  # This adapter's own listener command, which runs the plain blocking form with
  # no --timeout-ms so completion is a server event, and absorbs only the exact
  # transient interruption. Registering raw poll output is what let that
  # interruption reach the runner as a captured result.
  "$SCRIPT_DIR/fm-procevent.sh" register lavish "$id" \
    -- "$SCRIPT_DIR/fm-procevent-lavish.sh" poll "$real" || exit 1
  printf 'armed: %s\n' "$id"
  printf 'artifact: %s\n' "$real"
}

cmd_retire() {
  local artifact=${1-} id
  [ -n "$artifact" ] || usage
  id=$(cmd_source_id "$artifact") || exit 1
  "$SCRIPT_DIR/fm-procevent.sh" retire "$id"
}

# The bounded quiet retry described in the header. The bound is a constant
# because it is a property of the transient response, not an operator choice;
# only the delay takes an override, so a test can exercise the real bound
# without waiting it out.
POLL_RETRY_LIMIT=12
POLL_RETRY_DELAY_DEFAULT=5
POLL_RETRY_DELAY_MAX=60

# Exit 0 only for the exact two-line interruption, and nothing else. The whole
# response must be those two lines with those exact bytes: whitespace variants,
# a longer response that merely opens with them, and any other SERVER_ERROR are
# genuine errors this adapter must never swallow.
poll_response_filter() {  # <response-file>
  perl -e '
    use strict;
    use warnings;
    my ($stage) = @ARGV;
    my $expected = "error: Lavish Editor poll response was interrupted\ncode: SERVER_ERROR\n";
    open my $staged, ">", $stage or exit 2;
    binmode STDIN;
    binmode STDOUT;
    binmode $staged;
    my ($candidate, $streaming) = ("", 0);
    sub write_all {
      my ($handle, $bytes) = @_;
      my $offset = 0;
      while ($offset < length $bytes) {
        my $written = syswrite $handle, $bytes, length($bytes) - $offset, $offset;
        exit 2 unless defined $written;
        $offset += $written;
      }
    }
    while (1) {
      my $count = sysread STDIN, my $chunk, 65536;
      exit 2 unless defined $count;
      last if $count == 0;
      if ($streaming) {
        write_all(*STDOUT, $chunk);
        next;
      }
      my $room = length($expected) + 1 - length($candidate);
      my $take = length($chunk) < $room ? length($chunk) : $room;
      my $prefix = substr($chunk, 0, $take);
      $candidate .= $prefix;
      write_all($staged, $prefix);
      my $matches_prefix = length($candidate) <= length($expected)
        && substr($expected, 0, length($candidate)) eq $candidate;
      if (!$matches_prefix) {
        write_all(*STDOUT, $candidate);
        write_all(*STDOUT, substr($chunk, $take));
        $streaming = 1;
      }
    }
    exit 10 if !$streaming && $candidate eq $expected;
    write_all(*STDOUT, $candidate) unless $streaming;
  ' "$1"
}

# Seconds between retries. FM_LAVISH_POLL_RETRY_DELAY is a bounded test
# override; a malformed or out-of-range value is refused rather than quietly
# rounded, because silently changing a retry cadence is how a bound stops
# meaning anything.
poll_retry_delay() {
  local delay=${FM_LAVISH_POLL_RETRY_DELAY-}
  if [ -z "$delay" ]; then
    printf '%s\n' "$POLL_RETRY_DELAY_DEFAULT"
    return 0
  fi
  case "$delay" in
    *[!0-9]*) die "FM_LAVISH_POLL_RETRY_DELAY must be whole seconds from 0 to $POLL_RETRY_DELAY_MAX: $delay" ;;
  esac
  [ "$delay" -le "$POLL_RETRY_DELAY_MAX" ] \
    || die "FM_LAVISH_POLL_RETRY_DELAY must be whole seconds from 0 to $POLL_RETRY_DELAY_MAX: $delay"
  printf '%s\n' "$delay"
}

cmd_poll() {
  local artifact=${1-} delay attempt=0 response pipeline_status cleanup_command rc filter_rc
  local id child flushed=0
  [ -n "$artifact" ] || usage
  [ "$#" -eq 1 ] || usage
  command -v lavish-axi >/dev/null 2>&1 || die "lavish-axi is not installed"
  delay=$(poll_retry_delay) || exit 1
  id=$(cmd_source_id "$artifact") || exit 1
  response=$(mktemp "${TMPDIR:-/tmp}/fm-lavish-poll.XXXXXX") || die "cannot stage the poll response"
  pipeline_status=$(mktemp "${TMPDIR:-/tmp}/fm-lavish-poll-status.XXXXXX") \
    || { rm -f -- "$response"; die "cannot stage the poll status"; }
  printf -v cleanup_command 'rm -f -- %q %q' "$response" "$pipeline_status"
  # shellcheck disable=SC2064 # $cleanup_command must expand now, while the staged path is still set.
  trap "$cleanup_command" EXIT
  # Retirement stops this listener by signalling its process group, and bash runs
  # no EXIT trap for an uncaught signal, so each one cleans up the staged
  # response and then re-raises itself with the default disposition, leaving the
  # process dying exactly as the runner expects.
  local signal
  for signal in INT TERM HUP; do
    # shellcheck disable=SC2064 # Same reason: expand now, while both are set.
    trap "$cleanup_command; trap - $signal; kill -$signal $$" "$signal"
  done
  while :; do
    # The poll runs in the background only so queued replies can be delivered
    # while it waits; its output still streams straight to the runner.
    : > "$pipeline_status"
    {
      lavish-axi poll "$artifact" | poll_response_filter "$response"
      printf '%s %s\n' "${PIPESTATUS[0]}" "${PIPESTATUS[1]}" > "$pipeline_status"
    } &
    child=$!
    if [ "$flushed" -eq 0 ]; then
      flushed=1
      flush_on_listener_start "$id" "$child"
    fi
    wait "$child"
    read -r rc filter_rc < "$pipeline_status" || die "cannot read the poll status"
    case "$filter_rc" in
      0) break ;;
      10)
        if [ "$attempt" -lt "$POLL_RETRY_LIMIT" ]; then
          attempt=$((attempt + 1))
          sleep "$delay"
        else
          cat -- "$response"
          break
        fi
        ;;
      *) die "cannot classify the poll response" ;;
    esac
  done
  return "$rc"
}

# --- board replies (REPLIES in the header) ----------------------------------

REPLY_MAX_BYTES=65536
REPLY_TIMEOUT_DEFAULT=10
REPLY_TIMEOUT_MAX=60
# How long a starting listener keeps retrying a refused connection while its own
# poll brings the Lavish server up; the CLI itself waits 5 seconds for that.
LISTENER_FLUSH_TRIES=40
LISTENER_FLUSH_INTERVAL=0.25

reply_dir()  { printf '%s/lavish-replies/%s\n' "$STATE" "$1"; }
reply_lock() { printf '%s/lavish-replies/%s.lock\n' "$STATE" "$1"; }

reply_timeout() {
  local timeout=${FM_LAVISH_REPLY_TIMEOUT-}
  if [ -z "$timeout" ]; then
    printf '%s\n' "$REPLY_TIMEOUT_DEFAULT"
    return 0
  fi
  case "$timeout" in
    *[!0-9]*) die "FM_LAVISH_REPLY_TIMEOUT must be whole seconds from 1 to $REPLY_TIMEOUT_MAX: $timeout" ;;
  esac
  [ "$timeout" -ge 1 ] && [ "$timeout" -le "$REPLY_TIMEOUT_MAX" ] \
    || die "FM_LAVISH_REPLY_TIMEOUT must be whole seconds from 1 to $REPLY_TIMEOUT_MAX: $timeout"
  printf '%s\n' "$timeout"
}

sha256_hex() {  # <file>
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 < "$1" | awk '{print $1}'
  else
    sha256sum < "$1" | awk '{print $1}'
  fi
}

# One state per reply: delivered, uncertain, sending (a send that never
# finished), or pending.
reply_state() {  # <dir> <reply-id>
  if [ -e "$1/$2.delivered" ]; then printf 'delivered\n'
  elif [ -e "$1/$2.uncertain" ]; then printf 'uncertain\n'
  elif [ -e "$1/$2.sending" ]; then printf 'sending\n'
  else printf 'pending\n'
  fi
}

replies_pending() {  # <source-id>
  local dir rid
  dir=$(reply_dir "$1")
  [ -f "$dir/queue" ] || return 1
  while IFS= read -r rid; do
    [ -n "$rid" ] || continue
    case "$(reply_state "$dir" "$rid")" in pending|sending) return 0 ;; esac
  done < "$dir/queue"
  return 1
}

# Send one recorded reply. Exit 0 the server answered {"status":"sent"}; 3 no
# server accepted the connection, so nothing was sent; 4 the server refused the
# request before recording it (404 means it has no such session); 5 anything
# whose outcome cannot be known. The text is read from the ledger file, so its
# bytes never pass through a shell word.
post_reply() {  # <session-key> <text-file> <timeout-seconds>
  # shellcheck disable=SC2016 # JavaScript owns every ${...} in this literal program.
  node --input-type=module -e '
    import { readFileSync } from "node:fs";
    const [key, textFile, timeoutSeconds] = process.argv.slice(1);
    let host = (process.env.LAVISH_AXI_HOST || "").trim() || "127.0.0.1";
    if (host === "0.0.0.0") host = "127.0.0.1";
    else if (host === "::") host = "::1";
    if (host.includes(":") && !host.startsWith("[")) host = `[${host}]`;
    const port = Number(process.env.LAVISH_AXI_PORT || 4387);
    const url = `http://${host}:${port}/api/${key}/agent-reply`;
    const unreachable = new Set(["ECONNREFUSED", "ENOTFOUND", "EHOSTUNREACH", "ENETUNREACH", "EADDRNOTAVAIL"]);
    let text;
    try { text = readFileSync(textFile, "utf8"); } catch { process.exit(4); }
    let response;
    try {
      response = await fetch(url, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ text }),
        signal: AbortSignal.timeout(Number(timeoutSeconds) * 1000),
      });
    } catch (error) {
      process.exit(unreachable.has(error?.cause?.code ?? error?.code) ? 3 : 5);
    }
    if (response.status >= 400 && response.status < 500) {
      process.stdout.write(`${response.status}\n`);
      process.exit(4);
    }
    if (!response.ok) process.exit(5);
    let body;
    try { body = await response.json(); } catch { process.exit(5); }
    process.exit(body && body.status === "sent" ? 0 : 5);
  ' "$1" "$2" "$3" 2>/dev/null
}

# Deliver every queued reply for one board in recorded order, under the board's
# reply lock. Returns 0 when nothing is left queued, 3 when no server accepted
# the connection, and 4 when the server refused a reply before recording it;
# the reply that stopped the flush and every later one stay queued. A send left
# in flight by an interrupted earlier flush becomes uncertain, never re-sent.
# REPLY_REFUSAL carries the refusing HTTP status for the caller's message.
flush_replies_locked() {  # <source-id> <timeout-seconds>
  local id=$1 timeout=$2 dir rid rc
  dir=$(reply_dir "$id")
  REPLY_REFUSAL=
  [ -f "$dir/queue" ] || return 0
  while IFS= read -r rid; do
    [ -n "$rid" ] || continue
    case "$(reply_state "$dir" "$rid")" in
      delivered|uncertain) continue ;;
      sending)
        mv -f -- "$dir/$rid.sending" "$dir/$rid.uncertain" || return 5
        continue
        ;;
    esac
    (umask 077; : > "$dir/$rid.sending") || return 5
    rc=0
    REPLY_REFUSAL=$(post_reply "${id#lavish-}" "$dir/$rid.text" "$timeout") || rc=$?
    case "$rc" in
      0) mv -f -- "$dir/$rid.sending" "$dir/$rid.delivered" || return 5 ;;
      3|4) rm -f -- "$dir/$rid.sending"; return "$rc" ;;
      *) mv -f -- "$dir/$rid.sending" "$dir/$rid.uncertain" || return 5 ;;
    esac
  done < "$dir/queue"
  return 0
}

flush_replies() {  # <source-id> <timeout-seconds>
  local id=$1 lock rc=0
  lock=$(reply_lock "$id")
  (umask 077; mkdir -p "$(reply_dir "$id")") || return 5
  fm_lock_acquire_wait "$lock" || return 5
  flush_replies_locked "$id" "$2" || rc=$?
  fm_lock_release "$lock"
  return "$rc"
}

# A starting listener delivers what is still queued. Its own poll may be the
# thing bringing the Lavish server up, so a refused connection is retried for a
# bounded few seconds while that poll is still running, and then left for the
# next listener. Nothing here can stop or delay the poll itself.
flush_on_listener_start() {  # <source-id> <poll-pid>
  local id=$1 child=$2 timeout tries=0 rc
  replies_pending "$id" || return 0
  timeout=$(reply_timeout 2>/dev/null) || timeout=$REPLY_TIMEOUT_DEFAULT
  while :; do
    rc=0
    flush_replies "$id" "$timeout" || rc=$?
    [ "$rc" -eq 3 ] || return 0
    tries=$((tries + 1))
    [ "$tries" -lt "$LISTENER_FLUSH_TRIES" ] || return 0
    kill -0 "$child" 2>/dev/null || return 0
    sleep "$LISTENER_FLUSH_INTERVAL"
  done
}

cmd_reply() {
  local artifact=${1-} seq=${2-} text=${3-} id dir lock rid tmp digest before after rc=0 timeout
  [ "$#" -eq 3 ] || usage
  case "$seq" in ''|*[!0-9]*) die "sequence must be the captured result's nonnegative integer: $seq" ;; esac
  [ -n "$text" ] || die "reply text cannot be empty"
  [ "$(printf '%s' "$text" | wc -c | tr -d ' ')" -le "$REPLY_MAX_BYTES" ] \
    || die "reply text exceeds $REPLY_MAX_BYTES bytes"
  command -v node >/dev/null 2>&1 || die "node is required to deliver a board reply"
  timeout=$(reply_timeout) || exit 1
  id=$(cmd_source_id "$artifact") || exit 1
  dir=$(reply_dir "$id")
  lock=$(reply_lock "$id")
  (umask 077; mkdir -p "$dir") || die "cannot create the reply ledger"
  [ -d "$dir" ] && [ ! -L "$dir" ] || die "the reply ledger is not a private directory"
  tmp=$(umask 077; mktemp "$dir/.text.XXXXXX") || die "cannot stage the reply"
  printf '%s' "$text" > "$tmp" || { rm -f -- "$tmp"; die "cannot stage the reply"; }
  digest=$(sha256_hex "$tmp") || { rm -f -- "$tmp"; die "cannot digest the reply"; }
  rid="$seq-${digest:0:16}"
  fm_lock_acquire_wait "$lock" || { rm -f -- "$tmp"; die "cannot lock the board's replies"; }
  if [ -f "$dir/$rid.text" ]; then
    rm -f -- "$tmp"
  elif ! { mv -f -- "$tmp" "$dir/$rid.text" && printf '%s\n' "$rid" >> "$dir/queue"; }; then
    rm -f -- "$tmp"
    fm_lock_release "$lock"
    die "cannot record the reply"
  fi
  before=$(reply_state "$dir" "$rid")
  if [ "$before" = pending ] || [ "$before" = sending ]; then
    flush_replies_locked "$id" "$timeout" || rc=$?
  fi
  after=$(reply_state "$dir" "$rid")
  fm_lock_release "$lock"
  case "$after" in
    delivered)
      if [ "$before" = delivered ]; then
        printf 'already-delivered: %s\n' "$rid"
      else
        printf 'delivered: %s\n' "$rid"
      fi
      ;;
    uncertain)
      printf 'uncertain: %s\n' "$rid"
      printf 'error: the reply may or may not be on the board; it will not be sent again - check the board, and send a reworded reply if it is missing\n' >&2
      exit 1
      ;;
    *)
      if [ "$rc" -eq 4 ]; then
        printf 'queued: %s\n' "$rid"
        if [ "$REPLY_REFUSAL" = 404 ]; then
          printf 'error: Lavish has no session for this board; the reply stays queued for its next listener\n' >&2
        else
          printf 'error: Lavish refused the reply (HTTP %s); it stays queued for the next listener\n' "${REPLY_REFUSAL:-unknown}" >&2
        fi
        exit 1
      fi
      printf 'queued: %s (no Lavish server answered; the board'"'"'s next listener delivers it)\n' "$rid"
      ;;
  esac
}

# The generic runner's restart seam: only real, non-final feedback restarts at
# once. Terminal results retire instead, and errors wait for reconcile.
cmd_restart() {
  local file=${1-}
  [ -n "$file" ] || usage
  [ -f "$file" ] || die "result file does not exist: $file"
  [ "$(cmd_classify "$file")" = feedback ] || return 1
  if cmd_terminal "$file"; then
    return 1
  fi
  return 0
}

# Read one field of the response's leading `session:` block. Those fields are
# INDENTED, so each is read as the first indented match inside that block rather
# than an anchored whole-line match; anchoring on "^status:" silently never
# matches and treats every ended review as feedback. Confining the read to the
# leading block is also what stops prompt payload text from forging a session
# field. <field> is a fixed field name supplied by this adapter, never by input.
session_field() {  # <result-file> <field>
  awk -v field="$2" '
    $0 == "session:" { in_s=1; next }
    in_s && $0 !~ /^[[:space:]]/ { exit }
    in_s && $0 ~ "^[[:space:]]+" field ":[[:space:]]*[A-Za-z_]+[[:space:]]*$" {
      sub("^[[:space:]]+" field ":[[:space:]]*", ""); sub(/[[:space:]]*$/, ""); print; exit }
  ' "$1"
}

# Classify a completed result into a lifecycle state for the handler.
cmd_classify() {
  local file=${1-} status error_code error_message
  [ -n "$file" ] || usage
  [ -f "$file" ] || die "result file does not exist: $file"
  status=$(session_field "$file" status)
  case "$status" in
    feedback) printf 'feedback\n'; return 0 ;;
    ended)    printf 'ended\n'; return 0 ;;
    waiting)  printf 'waiting\n'; return 0 ;;
  esac
  error_message=$(awk 'NR == 1 && /^error:[[:space:]]*/ { sub(/^error:[[:space:]]*/, ""); print }' "$file")
  error_code=$(awk '
    NR == 1 && /^error:[[:space:]]*/ { in_error=1; next }
    in_error && /^code:[[:space:]]*[A-Z_]+[[:space:]]*$/ {
      sub(/^code:[[:space:]]*/, ""); sub(/[[:space:]]*$/, ""); print; exit }
    in_error { exit }
  ' "$file")
  if [ "$error_code" = NOT_FOUND ] || [[ "$error_message" == "No active Lavish Editor session"* ]]; then
    printf 'missing\n'
  else
    printf 'unknown\n'
  fi
}

# Whether a captured result ends this source, for the generic runner's automatic
# retirement. Lavish's notion of "ended" lives here and nowhere else: an ended
# session produces nothing further, a missing session has nothing left to
# produce, and the published poll delivers the final feedback of a `Send & End`
# review marked with session_ended and returns only empty ended sessions after
# it. Anything else - including an unreadable result - keeps the source armed.
cmd_terminal() {
  local file=${1-}
  [ -n "$file" ] || usage
  [ -f "$file" ] || die "result file does not exist: $file"
  case "$(cmd_classify "$file")" in
    ended|missing) return 0 ;;
  esac
  case "$(session_field "$file" session_ended)" in
    true|True|TRUE) return 0 ;;
  esac
  return 1
}

case "${1-}" in
  arm)       shift; cmd_arm "$@" ;;
  retire)    shift; cmd_retire "$@" ;;
  poll)      shift; cmd_poll "$@" ;;
  source-id) shift; cmd_source_id "$@" ;;
  classify)  shift; cmd_classify "$@" ;;
  terminal)  shift; cmd_terminal "$@" ;;
  restart)   shift; cmd_restart "$@" ;;
  reply)     shift; cmd_reply "$@" ;;
  ''|-h|--help|help) usage ;;
  *) die "unknown command: $1" ;;
esac
