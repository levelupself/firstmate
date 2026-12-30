#!/usr/bin/env bash
# Live acceptance check for the Lavish board reply path and immediate listener
# re-arm, against the INSTALLED lavish-axi rather than a stand-in.
#
# It runs a private Lavish server on its own free port with its own
# LAVISH_AXI_STATE_DIR, on a throwaway artifact in its own temp directory, so it
# can never see or touch any other Lavish session; it refuses to run if either
# isolation setting would resolve to the shared defaults. A captain message is
# injected exactly the way the board's browser client sends one (POST
# /api/<key>/prompts with a same-origin header), and the board's own event
# stream (/events/<key>: chat-sync and agent-presence) is the evidence for what
# the captain sees. It ends the session and stops only its own server.
#
# Usage: FM_LAVISH_LIVE_E2E=1 tests/fm-procevent-lavish-live-e2e.test.sh
set -u

if [ "${FM_LAVISH_LIVE_E2E:-0}" != 1 ]; then
  echo "skip: set FM_LAVISH_LIVE_E2E=1 to run the live Lavish reply and re-arm acceptance check"
  exit 0
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fail() { printf 'not ok - %s\n' "$1" >&2; exit 1; }
pass() { printf 'ok - %s\n' "$1"; }

command -v lavish-axi >/dev/null 2>&1 || fail "lavish-axi not found"
command -v node >/dev/null 2>&1 || fail "node not found"
LAVISH_VERSION=$(node -e 'const fs=require("fs"),p=require("path");const b=fs.realpathSync(process.argv[1]);console.log(JSON.parse(fs.readFileSync(p.join(p.dirname(b),"..","package.json"),"utf8")).version)' "$(command -v lavish-axi)" 2>/dev/null || echo unknown)
printf '# lavish-axi %s at %s\n' "$LAVISH_VERSION" "$(command -v lavish-axi)"

LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-lavish-live.XXXXXX") || fail "cannot create the lab directory"
export LAVISH_AXI_STATE_DIR="$LAB/lavish-state"
LAVISH_AXI_PORT=$(node -e 'const s=require("net").createServer();s.listen(0,"127.0.0.1",()=>{console.log(s.address().port);s.close()})')
export LAVISH_AXI_PORT
export LAVISH_AXI_NO_OPEN=1
unset LAVISH_AXI_HOST LAVISH_AXI_LINK_HOST
export FM_PROCEVENT_CLAIM_ROOT="$LAB/claims"
export FM_HOME="$LAB/home"
export FM_STATE_OVERRIDE="$FM_HOME/state"
mkdir -p "$FM_HOME/state" "$LAVISH_AXI_STATE_DIR"
case "$LAVISH_AXI_PORT" in ''|*[!0-9]*|4387) fail "refusing to run on the shared Lavish port: '$LAVISH_AXI_PORT'" ;; esac
[ "$LAVISH_AXI_STATE_DIR" != "$HOME/.lavish-axi" ] || fail "refusing to use the shared Lavish state directory"
BASE="http://127.0.0.1:$LAVISH_AXI_PORT"
ART="$LAB/board.html"
printf '<!doctype html><title>fm live e2e</title><h1>Throwaway acceptance board</h1>\n' > "$ART"

cleanup() {
  "$ROOT/bin/fm-procevent-lavish.sh" retire "$ART" >/dev/null 2>&1 || true
  "$ROOT/bin/fm-procevent.sh" sweep-home >/dev/null 2>&1 || true
  lavish-axi end "$ART" >/dev/null 2>&1 || true
  lavish-axi stop --port "$LAVISH_AXI_PORT" >/dev/null 2>&1 || true
  rm -rf "$LAB"
}
trap cleanup EXIT

# Read the board's own event stream once: print `presence=<state>` and one
# `agent=<json text>` line per agent message in the Conversation panel.
board_view() {
  node --input-type=module -e '
    const [base, key] = process.argv.slice(1);
    const ac = new AbortController();
    const timer = setTimeout(() => ac.abort(), 5000);
    let chat = null, presence = null, buf = "";
    try {
      const res = await fetch(`${base}/events/${key}`, { signal: ac.signal });
      for await (const chunk of res.body) {
        buf += Buffer.from(chunk).toString("utf8");
        let i;
        while ((i = buf.indexOf("\n\n")) !== -1) {
          const block = buf.slice(0, i); buf = buf.slice(i + 2);
          const event = /^event: (.*)$/m.exec(block)?.[1];
          const data = JSON.parse(/^data: (.*)$/m.exec(block)?.[1] ?? "null");
          if (event === "chat-sync") chat = data.chat;
          if (event === "agent-presence" && presence === null) presence = data.state;
        }
        if (chat !== null && presence !== null) break;
      }
    } catch {}
    clearTimeout(timer);
    ac.abort();
    console.log(`presence=${presence}`);
    for (const entry of chat || []) if (entry.role === "agent") console.log(`agent=${JSON.stringify(entry.text)}`);
    process.exit(0);
  ' "$BASE" "$1"
}
wait_presence() {  # <key> <state> [tries]
  local n=${3:-60}
  for _ in $(seq 1 "$n"); do
    board_view "$1" | grep -qx "presence=$2" && return 0
    sleep 0.25
  done
  return 1
}
owner() {
  "$ROOT/bin/fm-procevent.sh" list | awk -v id="$SID" '$1 == id {print $3}'
}
inject() {  # <key> <text>: send a captain message the way the board's browser does
  node -e '
    const [base, key, text] = process.argv.slice(1);
    fetch(`${base}/api/${key}/prompts`, {
      method: "POST",
      headers: { "content-type": "application/json", origin: base },
      body: JSON.stringify({ prompts: [{ uid: "fm-e2e-" + Date.now(), prompt: text, selector: "", tag: "", text: "" }] }),
    }).then(async (r) => { console.log(r.status, await r.text()); process.exit(r.ok ? 0 : 1); })
      .catch((e) => { console.error(e.message); process.exit(1); });
  ' "$BASE" "$1" "$2"
}

open_out=$(lavish-axi "$ART" --no-open 2>&1) || fail "lavish-axi could not open the throwaway board: $open_out"
case "$open_out" in *"127.0.0.1:$LAVISH_AXI_PORT"*) ;; *) fail "the throwaway board did not open on the private server: $open_out" ;; esac
SID=$("$ROOT/bin/fm-procevent-lavish.sh" source-id "$ART")
KEY=${SID#lavish-}
pass "opened a throwaway board on a private Lavish server (port $LAVISH_AXI_PORT)"

"$ROOT/bin/fm-procevent-lavish.sh" arm "$ART" >/dev/null || fail "arming the throwaway board failed"
"$ROOT/bin/fm-procevent.sh" reconcile >/dev/null || fail "reconcile failed"
wait_presence "$KEY" listening || fail "the board never showed a listening agent: $(board_view "$KEY")"
[ "$(owner)" = live ] || fail "the registered listener has no live owner: $(owner)"
pass "the registered listener is live and the board shows it listening"

MESSAGE="is this agent listening?"
inject "$KEY" "$MESSAGE" >/dev/null || fail "the captain-style message was not accepted"
RESULT=
for _ in $(seq 1 100); do
  for f in "$FM_HOME/state/procevent-inbox/$SID".*.result; do
    [ -e "$f" ] && RESULT=$f
  done
  [ -n "$RESULT" ] && break
  sleep 0.1
done
[ -n "$RESULT" ] || fail "the captain message was never captured"
[ "$("$ROOT/bin/fm-procevent-lavish.sh" classify "$RESULT")" = feedback ] || fail "the captured message is not feedback"
grep -qF "$MESSAGE" "$RESULT" || fail "the captured result does not carry the captain's message"
SEQ=${RESULT##*/"$SID".}; SEQ=${SEQ%.result}
pass "the captain message was captured as feedback (sequence $SEQ)"

# No reconcile runs here: only the runner's immediate restart can re-arm it.
wait_presence "$KEY" listening || fail "after the message the board had no listener: $(board_view "$KEY")"
[ "$(owner)" = live ] || fail "after the message the board has no live owner: $(owner)"
pass "the board is listened to again immediately, with no reconcile"

REPLY="Aye - listening. Reply from the live acceptance check."
out=$("$ROOT/bin/fm-procevent-lavish.sh" reply "$ART" "$SEQ" "$REPLY") || fail "reply failed: $out"
case "$out" in delivered:*) ;; *) fail "reply did not report delivery: $out" ;; esac
expected="agent=$(node -e 'console.log(JSON.stringify(process.argv[1]))' "$REPLY")"
view=$(board_view "$KEY")
[ "$(printf '%s\n' "$view" | grep -cxF "$expected")" = 1 ] \
  || fail "the reply is not in the board's Conversation panel exactly once: $view"
out=$("$ROOT/bin/fm-procevent-lavish.sh" reply "$ART" "$SEQ" "$REPLY") || fail "repeated reply failed: $out"
case "$out" in already-delivered:*) ;; *) fail "a repeated reply was not recognised: $out" ;; esac
view=$(board_view "$KEY")
[ "$(printf '%s\n' "$view" | grep -cxF "$expected")" = 1 ] || fail "a repeated reply was shown twice: $view"
pass "the reply appears in the board's Conversation panel exactly once, and a repeat sends nothing"

printf '%s\n' "$view" | grep -qx 'presence=listening' || fail "the board lost its listener after the reply: $view"
[ "$(owner)" = live ] || fail "the board has no live owner after the reply: $(owner)"
polls=$(pgrep -f -- "lavish-axi poll $(cd "$LAB" && pwd -P)/board.html" | wc -l | tr -d ' ')
[ "$polls" = 1 ] || fail "expected exactly one live poll for the throwaway board, found $polls"
"$ROOT/bin/fm-procevent.sh" handled "$SID" "$SEQ" >/dev/null || fail "acknowledging the handled message failed"
pass "exactly one live listener remains after the reply"

"$ROOT/bin/fm-procevent-lavish.sh" retire "$ART" >/dev/null || fail "retiring the throwaway board failed"
lavish-axi end "$ART" >/dev/null 2>&1 || fail "ending the throwaway session failed"
pass "retired the listener and ended the throwaway session"
