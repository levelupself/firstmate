#!/usr/bin/env bash
# Claude PreToolUse guard against turn-suspending interactive tools in a
# supervised firstmate primary.
#
# Claude supervision is Stop-owned: bin/fm-claude-stop-autoarm.sh arms the
# watcher only when a turn ends, and each watcher cycle closes on its first
# actionable event. AskUserQuestion, ExitPlanMode, and EnterPlanMode open a
# dialog that suspends the current turn until a human answers it. While that
# dialog is open no Stop fires, so no watcher runs and no worker result is seen,
# for as long as the captain is away from the screen. Asking in plain chat ends
# the turn instead, so the watcher arms while the captain thinks and the answer
# arrives as the next message.
#
# The tracked matcher in .claude/settings.json names exactly those three tools;
# this script refuses whatever that matcher routes to it.
# It is a separate owner from bin/fm-subagent-pretool-check.sh, whose contract
# is delegation-shape classification only.
#
# Scope: a genuine primary home (fm_primary_scope_matches: a plain checkout or a
# marked secondmate home) that needs supervision (fm_supervision_needed:
# in-flight task metadata, an X-mode relay poll, or a registered event source).
# Away mode is not exempt: the away daemon injects escalations into this pane,
# and an open dialog would swallow them.
# An idle home, a crewmate or scout task worktree, a non-firstmate repo, and a
# Cursor-delivered payload (Cursor owns its own turn boundary) are inert.
# The settings entry is also inert under Grok, which loads Claude settings but
# has its own turn-end registration (docs/turnend-guard.md "Harness
# integrations").
# The live validation record is in docs/verification/supervision.md
# "Interactive-dialog guard".
#
# Usage:
#   <Claude PreToolUse JSON on stdin> | bin/fm-interactive-pretool-check.sh
#
# Exit/output contract (Claude deny shape shared with the sibling guards):
#   ALLOW - exit 0 and no output.
#   DENY  - exit 2, a Claude deny object on stderr, nothing on stdout.
#   PASS THROUGH - malformed or empty stdin, or missing jq: exit 0, no output.
set -u

case "${1:-}" in
  -h|--help)
    sed -n '2,/^set -u$/p' "$0" | sed -e '$d' -e 's/^# \{0,1\}//'
    exit 0
    ;;
esac

PAYLOAD=$(cat 2>/dev/null || true)
[ -n "$PAYLOAD" ] || exit 0
command -v jq >/dev/null 2>&1 || exit 0
TOOL=$(printf '%s' "$PAYLOAD" | jq -r '.tool_name // empty' 2>/dev/null) || exit 0
[ -n "$TOOL" ] || exit 0

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" 2>/dev/null && pwd -P) || exit 0
FM_ROOT=${FM_ROOT_OVERRIDE:-$(CDPATH='' cd -- "$SCRIPT_DIR/.." 2>/dev/null && pwd -P)} || exit 0
FM_HOME=${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}
STATE=${FM_STATE_OVERRIDE:-$FM_HOME/state}

# shellcheck source=bin/fm-hook-host-lib.sh
. "$SCRIPT_DIR/fm-hook-host-lib.sh"
fm_hook_payload_is_foreign_host "$PAYLOAD" && exit 0

# shellcheck source=bin/fm-primary-scope-lib.sh
. "$SCRIPT_DIR/fm-primary-scope-lib.sh"
fm_primary_scope_matches "$FM_ROOT" "$STATE" || exit 0

# shellcheck source=bin/fm-supervision-lib.sh
. "$SCRIPT_DIR/fm-supervision-lib.sh"
fm_supervision_needed "$STATE" || exit 0

REASON="[interactive-turn-hold] $TOOL opens a dialog that suspends this turn until the captain answers, and firstmate supervision re-arms only when a turn ends, so the fleet would go unsupervised for as long as the dialog stays open. Ask the question in plain chat instead and end the turn; the answer arrives as the next message while the watcher runs."

json_escape() {
  printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' | tr '\n' ' '
}

printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny"},"systemMessage":"%s"}\n' "$(json_escape "$REASON")" >&2
exit 2
