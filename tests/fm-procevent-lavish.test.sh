#!/usr/bin/env bash
# Behavior tests for the Lavish adapter's board reply path and its immediate
# listener re-arm, driven through the adapter's public commands and the real
# generic runner.
#
# The stand-in `lavish-axi` records every poll it serves, holds a per-board
# liveness marker while it blocks, and records OVERLAP if a second poll for the
# same board starts while one is still live, so "at most one listener per board"
# is observed at every point rather than sampled. A stand-in Lavish HTTP server
# records every agent reply it receives, which is what the board's Conversation
# panel shows.
#
# Usage: fm-procevent-lavish.test.sh [rearm|reply]   (default: both sections)
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP_ROOT=$(fm_test_tmproot fm-procevent-lavish-tests)
export FM_PROCEVENT_CLAIM_ROOT="$TMP_ROOT/claims"
export FM_LAVISH_POLL_RETRY_DELAY=0
SECTION=${1:-all}

command -v node >/dev/null 2>&1 || fail "node is required for the stand-in Lavish server"

# --- stand-in lavish-axi ------------------------------------------------------
LAVISH_BIN=$(fm_fakebin "$TMP_ROOT/lavish-stub")
cat > "$LAVISH_BIN/lavish-axi" <<'SH'
#!/usr/bin/env bash
# `lavish-axi poll <file> [...]`. Poll n follows word n of LAVISH_SCRIPT (the
# last word repeats): `feedback` blocks until $LAVISH_TRIGGERS/<n> exists and then
# returns non-final feedback; `ended` returns an ended session at once; `block`
# blocks until its trigger and then returns feedback too.
[ "${1-}" = poll ] || { printf 'error: stub supports only poll\n'; exit 1; }
file=$2
n=$(cat "$LAVISH_COUNT" 2>/dev/null || echo 0)
n=$((n + 1))
printf '%s\n' "$n" > "$LAVISH_COUNT"
printf 'start %s pid=%s args=%s\n' "$n" "$$" "${*:2}" >> "$LAVISH_LOG"
live="$LAVISH_LIVE/$(printf '%s' "$file" | cksum | cut -d' ' -f1)"
if ! mkdir "$live" 2>/dev/null; then
  other=$(cat "$live/pid" 2>/dev/null || true)
  if [ -n "$other" ] && kill -0 "$other" 2>/dev/null; then
    printf 'OVERLAP %s with pid=%s\n' "$n" "$other" >> "$LAVISH_LOG"
  fi
  rm -rf "$live"; mkdir -p "$live"
fi
printf '%s\n' "$$" > "$live/pid"
finish() { rm -rf "$live"; printf 'end %s pid=%s\n' "$n" "$$" >> "$LAVISH_LOG"; }
trap 'finish; exit 143' TERM INT HUP
read -r -a plan <<< "$LAVISH_SCRIPT"
i=$((n - 1))
[ "$i" -ge "${#plan[@]}" ] && i=$((${#plan[@]} - 1))
case "${plan[$i]}" in
  ended)
    finish
    printf 'session:\n  file: %s\n  status: ended\n  ended_by: user\n' "$file"
    exit 0 ;;
  feedback|block)
    while [ ! -e "$LAVISH_TRIGGERS/$n" ]; do sleep 0.05; done
    finish
    printf 'session:\n  file: %s\n  status: feedback\nfeedback[1]{text}:\n  message %s from the captain\n' "$file" "$n"
    exit 0 ;;
esac
SH
chmod +x "$LAVISH_BIN/lavish-axi"
export PATH="$LAVISH_BIN:$PATH"

# --- stand-in Lavish server ---------------------------------------------------
SERVER_JS="$TMP_ROOT/lavish-server.mjs"
cat > "$SERVER_JS" <<'JS'
import http from "node:http";
import fs from "node:fs";
const [portFile, logFile, modeFile, port] = process.argv.slice(2);
const mode = () => { try { return fs.readFileSync(modeFile, "utf8").trim() || "ok"; } catch { return "ok"; } };
const server = http.createServer((req, res) => {
  let body = "";
  req.on("data", (c) => { body += c; });
  req.on("end", () => {
    if (req.method === "GET" && req.url === "/health") {
      res.setHeader("content-type", "application/json");
      res.end(JSON.stringify({ ok: true, app: "lavish-axi", version: "stub" }));
      return;
    }
    const m = req.url.match(/^\/api\/([^/]+)\/agent-reply$/);
    if (req.method === "POST" && m) {
      let text = null;
      try { text = JSON.parse(body).text; } catch {}
      const current = mode();
      fs.appendFileSync(logFile, JSON.stringify({ key: m[1], text, mode: current }) + "\n");
      if (current === "hang") return;
      if (current === "404") { res.statusCode = 404; res.end('{"error":"session not found"}'); return; }
      if (current === "500") { res.statusCode = 500; res.end('{"error":"boom"}'); return; }
      res.setHeader("content-type", "application/json");
      res.end('{"status":"sent"}');
      return;
    }
    res.statusCode = 404;
    res.end("{}");
  });
});
server.listen(Number(port || 0), "127.0.0.1", () => {
  fs.writeFileSync(portFile + ".tmp", String(server.address().port));
  fs.renameSync(portFile + ".tmp", portFile);
});
JS
SERVER_PID=
SERVER_LOG="$TMP_ROOT/server.log"
SERVER_MODE="$TMP_ROOT/server.mode"
: > "$SERVER_LOG"
start_server() {  # [port]
  rm -f "$TMP_ROOT/server.port"
  node "$SERVER_JS" "$TMP_ROOT/server.port" "$SERVER_LOG" "$SERVER_MODE" "${1:-0}" &
  SERVER_PID=$!
  wait_for "$TMP_ROOT/server.port" || fail "stand-in Lavish server did not start"
  LAVISH_AXI_PORT=$(cat "$TMP_ROOT/server.port")
  export LAVISH_AXI_PORT
}
stop_server() {
  [ -n "$SERVER_PID" ] || return 0
  kill "$SERVER_PID" 2>/dev/null || true
  wait "$SERVER_PID" 2>/dev/null || true
  SERVER_PID=
}

# --- helpers ------------------------------------------------------------------
TRACKED_HOMES=()
teardown() {
  local home
  for home in ${TRACKED_HOMES[@]+"${TRACKED_HOMES[@]}"}; do
    FM_HOME="$home" "$ROOT/bin/fm-procevent.sh" sweep-home >/dev/null 2>&1 || true
  done
  stop_server
  fm_test_cleanup
}
trap teardown EXIT

wait_for() {  # <file> [tries]
  local f=$1 n=${2:-100}
  for _ in $(seq 1 "$n"); do [ -s "$f" ] && return 0; sleep 0.1; done
  return 1
}
wait_grep() {  # <pattern> <file> [tries]
  local n=${3:-100}
  for _ in $(seq 1 "$n"); do grep -qF -- "$1" "$2" 2>/dev/null && return 0; sleep 0.1; done
  return 1
}
starts() { grep -c '^start ' "$LAVISH_LOG" 2>/dev/null || true; }
count_results() {  # <home> <source-id>
  local g n=0
  for g in "$1/state/procevent-inbox/$2".*.result; do
    [ -e "$g" ] && n=$((n + 1))
  done
  printf '%s\n' "$n"
}
owner_of() {  # <home> <source-id>: the `list` OWNER column, or "unregistered"
  local line
  line=$(FM_HOME="$1" "$ROOT/bin/fm-procevent.sh" list | awk -v id="$2" '$1 == id {print $3}')
  printf '%s\n' "${line:-unregistered}"
}
assert_no_overlap() {  # <label>
  if grep -q '^OVERLAP' "$LAVISH_LOG" 2>/dev/null; then
    fail "$1: two listeners polled one board at once"$'\n'"$(cat "$LAVISH_LOG")"
  fi
}
replies_for() {  # <session-key>: how many agent replies the server received for it
  grep -c "\"key\":\"$1\"" "$SERVER_LOG" 2>/dev/null || true
}
# A fresh board, home, and stand-in script. Sets HOME_DIR ART SID KEY.
new_board() {  # <name> <script>
  HOME_DIR="$TMP_ROOT/$1-home"
  mkdir -p "$HOME_DIR/state"
  TRACKED_HOMES+=("$HOME_DIR")
  ART="$TMP_ROOT/$1-board.html"
  printf '<h1>%s</h1>\n' "$1" > "$ART"
  SID=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$ART")
  KEY=${SID#lavish-}
  LAVISH_COUNT="$TMP_ROOT/$1-count"
  LAVISH_LOG="$TMP_ROOT/$1-polls.log"
  LAVISH_TRIGGERS="$TMP_ROOT/$1-triggers"
  LAVISH_LIVE="$TMP_ROOT/$1-live"
  LAVISH_SCRIPT=$2
  mkdir -p "$LAVISH_TRIGGERS" "$LAVISH_LIVE"
  : > "$LAVISH_LOG"
  export LAVISH_COUNT LAVISH_LOG LAVISH_TRIGGERS LAVISH_LIVE LAVISH_SCRIPT
}
pe() { FM_HOME="$HOME_DIR" "$ROOT/bin/fm-procevent.sh" "$@"; }
lav() { FM_HOME="$HOME_DIR" "$ROOT/bin/fm-procevent-lavish.sh" "$@"; }

# --- defect 2: the board is listened to again the moment feedback lands -------
section_rearm() {
  # Captain feedback is captured, and a fresh listener starts in the same cycle:
  # no reconcile runs after the first one, so only the runner can have started it.
  new_board rearm "feedback block"
  lav arm "$ART" >/dev/null
  pe reconcile >/dev/null
  wait_grep 'start 1 ' "$LAVISH_LOG" || fail "the first listener never started"
  : > "$LAVISH_TRIGGERS/1"
  wait_for "$HOME_DIR/state/.wake-queue" || fail "captain feedback produced no wake"
  wait_grep 'start 2 ' "$LAVISH_LOG" 50 \
    || fail "after capturing feedback the board had no listener until the next reconcile"$'\n'"$(cat "$LAVISH_LOG")"
  [ "$(owner_of "$HOME_DIR" "$SID")" = live ] \
    || fail "the re-armed board does not show a live owner: $(owner_of "$HOME_DIR" "$SID")"
  [ "$(count_results "$HOME_DIR" "$SID")" = 1 ] \
    || fail "one captain message produced $(count_results "$HOME_DIR" "$SID") captured results"
  for _ in 1 2 3; do pe reconcile >/dev/null; sleep 0.2; done
  [ "$(starts)" = 2 ] || fail "reconcile started a duplicate listener for an owned board: $(starts) polls"
  assert_no_overlap "immediate re-arm"
  pass "captain feedback is captured and the board is listened to again in the same cycle, with one owner"

  # A second message on the re-armed listener re-arms again the same way.
  : > "$LAVISH_TRIGGERS/2"
  wait_grep 'start 3 ' "$LAVISH_LOG" 50 || fail "the second message did not re-arm the board"
  [ "$(count_results "$HOME_DIR" "$SID")" = 2 ] || fail "the second message was not captured once"
  assert_no_overlap "repeated re-arm"
  lav retire "$ART" >/dev/null
  pass "every non-final message re-arms the board exactly once"

  # A terminal `ended` still retires the source, and nothing polls it again.
  new_board ended "feedback ended"
  lav arm "$ART" >/dev/null
  pe reconcile >/dev/null
  wait_grep 'start 1 ' "$LAVISH_LOG" || fail "the ended board's first listener never started"
  : > "$LAVISH_TRIGGERS/1"
  wait_grep 'start 2 ' "$LAVISH_LOG" 50 || fail "the ended board was not re-armed after its feedback"
  for _ in $(seq 1 50); do
    [ "$(owner_of "$HOME_DIR" "$SID")" = unregistered ] && break
    sleep 0.1
  done
  [ "$(owner_of "$HOME_DIR" "$SID")" = unregistered ] || fail "an ended board stayed registered"
  for _ in 1 2 3; do pe reconcile >/dev/null; sleep 0.2; done
  [ "$(starts)" = 2 ] || fail "an ended board kept being polled: $(starts) polls"
  assert_absent "$FM_PROCEVENT_CLAIM_ROOT/$SID.claim" "an ended board released its claim"
  assert_no_overlap "ended retirement"
  pass "a terminal ended result still retires the board after a re-armed listener"

  # A runner that dies between capture and re-arm is recovered by reconcile with
  # exactly one replacement listener and no duplicated capture.
  new_board crash "feedback block"
  lav arm "$ART" >/dev/null
  FM_PROCEVENT_TEST_DELAY_BEFORE_RESTART=5 pe reconcile >/dev/null
  wait_grep 'start 1 ' "$LAVISH_LOG" || fail "the crash board's first listener never started"
  local claim pid
  claim="$FM_PROCEVENT_CLAIM_ROOT/$SID.claim"
  pid=$(sed -n 2p "$claim")
  : > "$LAVISH_TRIGGERS/1"
  wait_for "$HOME_DIR/state/.wake-queue" || fail "the crash board's feedback produced no wake"
  [ "$(count_results "$HOME_DIR" "$SID")" = 1 ] || fail "the crash board did not capture its feedback"
  # Only the runner this suite started, identified by its recorded claim, is
  # stopped, and only while it is still that runner's live process group.
  [ "$(sed -n 2p "$claim" 2>/dev/null)" = "$pid" ] && kill -0 -"$pid" 2>/dev/null \
    || fail "the runner was not waiting between capture and re-arm"
  kill -KILL -"$pid" 2>/dev/null || true
  for _ in $(seq 1 50); do kill -0 -"$pid" 2>/dev/null || break; sleep 0.1; done
  [ "$(starts)" = 1 ] || fail "a listener started before the crashed runner was reconciled"
  [ "$(owner_of "$HOME_DIR" "$SID")" = none ] || fail "the crashed runner still reads as an owner"
  pe reconcile >/dev/null
  wait_grep 'start 2 ' "$LAVISH_LOG" 50 || fail "reconcile did not recover the crashed board's listener"
  for _ in 1 2 3; do pe reconcile >/dev/null; sleep 0.2; done
  [ "$(starts)" = 2 ] || fail "recovery duplicated the listener: $(starts) polls"
  [ "$(count_results "$HOME_DIR" "$SID")" = 1 ] || fail "recovery duplicated the captured feedback"
  [ "$(owner_of "$HOME_DIR" "$SID")" = live ] || fail "the recovered board has no live owner"
  assert_no_overlap "crash recovery"
  lav retire "$ART" >/dev/null
  pass "a crash between capture and re-arm is recovered by reconcile with one listener and one capture"
}

# --- defect 1: every captain message can be answered on the board -------------
section_reply() {
  printf 'ok\n' > "$SERVER_MODE"
  start_server

  # A reply to a live board reaches its Conversation panel exactly once, and the
  # reply starts no poll of its own: the one registered listener stays the only one.
  new_board reply "block"
  lav arm "$ART" >/dev/null
  pe reconcile >/dev/null
  wait_grep 'start 1 ' "$LAVISH_LOG" || fail "the reply board's listener never started"
  local out status
  out=$(lav reply "$ART" 1 "Aye, listening - working on it.") \
    || fail "reply to a live board failed: $out"
  assert_contains "$out" "delivered:" "reply reports delivery"
  [ "$(replies_for "$KEY")" = 1 ] || fail "the board received $(replies_for "$KEY") replies, not one"
  assert_grep '"text":"Aye, listening - working on it."' "$SERVER_LOG" "the board shows the exact reply text"
  out=$(lav reply "$ART" 1 "Aye, listening - working on it.") || fail "a repeated reply failed: $out"
  assert_contains "$out" "already-delivered:" "a repeated reply is recognised as delivered"
  [ "$(replies_for "$KEY")" = 1 ] || fail "a repeated reply was re-sent"
  lav reply "$ART" 1 "Aye, listening - working on it." >/dev/null &
  local p1=$!
  lav reply "$ART" 1 "Aye, listening - working on it." >/dev/null &
  local p2=$!
  wait "$p1"; wait "$p2"
  [ "$(replies_for "$KEY")" = 1 ] || fail "concurrent duplicate replies were sent twice"
  [ "$(starts)" = 1 ] || fail "replying started its own poll: $(starts) polls"
  [ "$(owner_of "$HOME_DIR" "$SID")" = live ] || fail "the board lost its listener after a reply"
  assert_no_overlap "reply to a live board"
  pass "a reply reaches the live board exactly once, duplicates are idempotent, and one listener remains"

  # A second, different reply to the same message is its own reply, in order.
  out=$(lav reply "$ART" 1 "Done - the board is updated.") || fail "a follow-up reply failed: $out"
  [ "$(replies_for "$KEY")" = 2 ] || fail "a distinct follow-up reply was not delivered"
  lav retire "$ART" >/dev/null
  pass "a distinct follow-up reply to the same message is delivered once"

  # With no Lavish server reachable the reply is queued durably, survives a
  # runner restart, and the next listener delivers it - in order, exactly once.
  new_board queued "block"
  local port=$LAVISH_AXI_PORT
  stop_server
  out=$(lav reply "$ART" 4 "First queued answer.") || fail "a queued reply failed: $out"
  assert_contains "$out" "queued:" "an unreachable board queues the reply"
  out=$(lav reply "$ART" 4 "Second queued answer.") || fail "a second queued reply failed: $out"
  [ "$(replies_for "$KEY")" = 0 ] || fail "a reply was recorded with no server running"
  start_server "$port"
  lav arm "$ART" >/dev/null
  pe reconcile >/dev/null
  wait_grep 'start 1 ' "$LAVISH_LOG" || fail "the queued board's listener never started"
  for _ in $(seq 1 50); do [ "$(replies_for "$KEY")" -ge 2 ] && break; sleep 0.1; done
  [ "$(replies_for "$KEY")" = 2 ] || fail "the next listener delivered $(replies_for "$KEY") of 2 queued replies"
  [ "$(grep "\"key\":\"$KEY\"" "$SERVER_LOG" | sed -n 1p | grep -c 'First queued')" = 1 ] \
    || fail "queued replies were delivered out of order"
  # A runner restart must not re-send what was delivered.
  lav retire "$ART" >/dev/null
  lav arm "$ART" >/dev/null
  pe reconcile >/dev/null
  wait_grep 'start 2 ' "$LAVISH_LOG" || fail "the restarted listener never started"
  sleep 1
  [ "$(replies_for "$KEY")" = 2 ] || fail "a restarted listener re-sent delivered replies"
  out=$(lav reply "$ART" 4 "First queued answer.") || fail "a repeat of a delivered queued reply failed"
  assert_contains "$out" "already-delivered:" "a delivered queued reply is not sent again"
  assert_no_overlap "queued reply"
  lav retire "$ART" >/dev/null
  pass "a reply queued with no listener is delivered once, in order, by the next listener"

  # A reply whose outcome cannot be known is never re-sent automatically.
  new_board uncertain "block"
  printf 'hang\n' > "$SERVER_MODE"
  status=0
  out=$(FM_LAVISH_REPLY_TIMEOUT=1 lav reply "$ART" 7 "Maybe delivered." 2>&1) || status=$?
  [ "$status" -ne 0 ] || fail "an unconfirmed reply reported success"
  assert_contains "$out" "uncertain:" "an unconfirmed reply is reported as uncertain"
  printf 'ok\n' > "$SERVER_MODE"
  lav arm "$ART" >/dev/null
  pe reconcile >/dev/null
  wait_grep 'start 1 ' "$LAVISH_LOG" || fail "the uncertain board's listener never started"
  sleep 1
  status=0
  out=$(lav reply "$ART" 7 "Maybe delivered." 2>&1) || status=$?
  [ "$status" -ne 0 ] || fail "a repeated uncertain reply reported success"
  [ "$(replies_for "$KEY")" = 1 ] || fail "an uncertain reply was re-sent: $(replies_for "$KEY") sends"
  lav retire "$ART" >/dev/null
  pass "a reply whose delivery cannot be confirmed is reported and never re-sent"

  # A board Lavish no longer knows keeps the reply queued and says so.
  new_board missing "block"
  printf '404\n' > "$SERVER_MODE"
  status=0
  out=$(lav reply "$ART" 9 "Anyone there?" 2>&1) || status=$?
  [ "$status" -ne 0 ] || fail "a reply to an unknown session reported success"
  assert_contains "$out" "no session" "a reply to an unknown session explains why"
  printf 'ok\n' > "$SERVER_MODE"
  out=$(lav reply "$ART" 9 "Anyone there?") || fail "a retried reply after the session returned failed: $out"
  assert_contains "$out" "delivered:" "the queued reply is delivered once the session exists"
  [ "$(grep "\"key\":\"$KEY\"" "$SERVER_LOG" | grep -c '"mode":"ok"')" = 1 ] \
    || fail "the reply to a returning session was not delivered exactly once"
  pass "a reply to a session Lavish does not know stays queued and is delivered once it exists"

  # Malformed requests are refused before anything is recorded or sent.
  for bad in "x" ""; do
    status=0
    if [ "$bad" = x ]; then
      lav reply "$ART" x "text" >/dev/null 2>&1 || status=$?
    else
      lav reply "$ART" 3 "" >/dev/null 2>&1 || status=$?
    fi
    [ "$status" -ne 0 ] || fail "reply accepted a malformed request: '$bad'"
  done
  pass "reply refuses a non-numeric sequence and empty text"
  stop_server
}

case "$SECTION" in
  rearm) section_rearm ;;
  reply) section_reply ;;
  all) section_rearm; section_reply ;;
  *) fail "unknown section: $SECTION" ;;
esac
