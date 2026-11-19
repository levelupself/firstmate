#!/usr/bin/env bash
# Scaffold a crewmate brief or persistent secondmate charter at
# data/<task-id>/brief.md under the active firstmate home.
# For ordinary tasks, the standard Setup/Rules/Definition-of-done contract is
# filled in. Firstmate then replaces the {TASK} placeholder with the task
# description, acceptance criteria, and context, and may adjust other sections
# when the task genuinely deviates (e.g. working an existing external PR instead
# of shipping a new one).
# Keep additions task-specific rather than repeating lifecycle instructions.
# Usage: fm-brief.sh <task-id> <repo-name> --mode <no-mistakes|direct-PR|local-only> [--herdr-lab]
#        fm-brief.sh <task-id> <repo-name> --scout [--herdr-lab]
#        fm-brief.sh <task-id> --secondmate {<project>...|--no-projects}
#   --scout writes the scout contract instead: the deliverable is a report at
#   data/<task-id>/report.md (no branch, no push, no PR) and the worktree is scratch.
#   --secondmate writes a persistent secondmate charter. The project list
#   is cloned into the secondmate home, while the natural-language scope
#   tells the main firstmate when to route work there; routine churn stays in its own home;
#   captain-relevant escalations and marked from-firstmate replies append to this
#   home's status file.
#   --no-projects writes a project-less charter for a domain whose subject is the
#   firstmate repo itself (its home is a firstmate worktree, its crews take pooled
#   worktrees of the same repo). It is mutually exclusive with a project list, and
#   omitting both still fails loudly so an accidental omission is never silent.
#   Set FM_SECONDMATE_CHARTER='<charter>' to fill the charter text.
#   Set FM_SECONDMATE_SCOPE='<scope>' to write a routing scope distinct from the charter text.
#   --herdr-lab is mandatory when the task will issue Herdr lifecycle commands.
#   It adds the hard isolation contract backed by bin/fm-herdr-lab.sh.
#   The flag must be explicit because {TASK} is filled after scaffolding and the
#   caller-supplied repo string cannot reliably identify this repo. Briefs made
#   without it carry a loud declaration so an omitted contract cannot be silent.
# For ship tasks, --mode is REQUIRED and shapes the definition of done. Firstmate
# resolves it per task at intake (AGENTS.md section 7); data/projects.md holds the
# captain's standing posture as context, and this script never reads it:
#   no-mistakes  implement -> /no-mistakes pipeline -> PR -> configured merge authority
#   direct-PR    implement -> push + open PR via gh-axi (no pipeline) -> configured merge authority
#   local-only   implement on branch, stop and report "ready in branch" (no push/PR);
#                the configured merge authority approves, firstmate merges to local main
# Each ship mode names exactly one terminal report and ties the status protocol's
# "done:" verb to it, so a worker that has committed but not reached that mode's
# gate has no wording it can honestly read as finished.
# Ship briefs begin with a worktree-isolation assertion before the branch step.
# Ship briefs prohibit skip-worktree and assume-unchanged index flags because
# they conceal tracked changes from ordinary dirty-worktree checks.
# Ship and scout briefs limit signals to processes the worker started and
# recorded; the crew signal guard (docs/signal-guard.md) enforces that only on
# harnesses with a per-task pre-tool hook, so this line is the whole defense
# on the others.
# Ship briefs require behavioral tests red-first - observed failing before the
# implementation exists - because a retroactive check goes stale on the next fix
# round and an assertion written last describes the code rather than the product.
# Tests with no meaningful red state are exempt, and the retroactive check remains
# only as a disclosed fallback pinned to the shipped head.
# Every task report also binds each verification observation to one full commit
# SHA and the narrow proof-file set defined below. That set follows what the
# observation actually exercised, never every path the worker happened to edit,
# so firstmate can target post-pipeline re-verification without recreating the
# broad trigger the captain rejected.
# A ship's terminal report also binds any relied-on full-suite run to the exact
# clean commit it tested and states its observed pass and fail counts.
# A no-mistakes ship brief keeps its checks-based ready signal only when the
# repository's current GitHub state proves both that Actions is enabled and that
# the default-branch head has at least one test-oriented check run emitted by
# GitHub Actions. Test orientation is established conservatively from explicit
# testing, linting, type-checking, verification, coverage, unit, integration,
# end-to-end, or behavior language in the check name.
# The probe resolves the repository from its local origin remote, never its
# project name. Disabled Actions, zero recognized test checks, an unresolvable
# checkout or remote, and every API or response error all select the stricter
# full-local-suite ready signal.
# Scout tasks ignore mode - their deliverable is a report, not a merge.
# no-mistakes-prod-only is a registry policy, not a task mode; resolve it to one of
# the three concrete modes at intake before calling this script.
# The generated ship brief records the chosen mode as a fixed machine-readable
# "Delivery contract: mode=<mode>" line. bin/fm-spawn.sh reads that line and refuses
# to launch a ship task whose explicit --mode disagrees, so an adjusted brief and the
# recorded task metadata cannot drift apart.
# Ship briefs begin with a worktree-isolation assertion before the branch step.
# --mode is refused on scout and secondmate scaffolds: a scout's deliverable is a
# report rather than a merge, and a charter is not a delivery contract.
# There is no --yolo flag here. The worker never owns approval decisions, so yolo is
# a spawn-time and firstmate-side input only (AGENTS.md section 7).
# Every scaffold's status protocol distinguishes the configured
# declared-external-wait verb (FM_CLASSIFY_PAUSED_VERB, default "paused") from
# "blocked:": pause for a known external wait expected to clear on its own,
# blocked when firstmate must act. Ship and scout scaffolds also teach the
# long-run=<path> working: token (fm-classify-lib.sh FM_CLASSIFY_LONG_RUN_TOKEN)
# that names the file a long quiet foreground job keeps writing, so the watcher
# can judge liveness from that file instead of wedge-escalating the pane.
# Ship briefs also teach workers to append the
# configured captain-held verb after escalating a decision and parking idle.
# The shared repeated-obstacle rule keys on a repeated attempt that learned
# nothing new, not on how many times a diagnosed defect recurs: a worker fixing
# instances of one known defect or holding an untried route keeps going, while
# a worker looping on a wall it cannot move stops and asks for help.
# Ship tasks include a project-memory section so durable project-intrinsic
# learnings can be committed to AGENTS.md through the project's delivery path;
# it carries the AGENTS.md authoring bar (widely useful knowledge only, pointers
# over copied detail) and has the crewmate add the fm-ensure-agents-md.sh
# self-governance section when a touched project AGENTS.md lacks it.
# Ship briefs carry a commit section that gives the working repository's own
# commit co-author rule precedence over the worker's launch instructions,
# harness configuration, and any co-author trailer they inject automatically.
# The section points at that repository's rule rather than restating one, and
# frames the prohibition as agent identity rather than one literal trailer
# string, so it survives the harness rewording the trailer; a trailer
# crediting a human co-author is unaffected.
# Ship and scout briefs carry a turn-ending section stating the mechanism that
# strands workers: ending a turn stops the worker and nothing resumes it, so a
# turn must never end while a background command, watcher, or wait it started is
# still running. The section names that concrete failure and the foreground
# alternative because the bare rule alone did not land with workers who believed
# another turn would arrive on its own; it is worded around the turn, not any
# one command, so it survives changing tooling.
# Refuses to overwrite an existing brief.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0"
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
esac

# shellcheck source=bin/fm-marker-lib.sh
. "$SCRIPT_DIR/fm-marker-lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
PAUSED_VERB=${FM_CLASSIFY_PAUSED_VERB:-$FM_CLASSIFY_PAUSED_VERB_DEFAULT}
CAPTAIN_HELD_VERB=${FM_CLASSIFY_CAPTAIN_HELD_VERB:-$FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT}
IFS= read -r -d '' SEARCH_GUIDANCE <<'EOF' || true
`ast-grep` is an optional structural-search aid for code questions where text search over-matches; invoke it only as `ast-grep`, never `sg`.
Keep `rg` as the text-search baseline, and hand-check unfamiliar ast-grep patterns because a plausible wrong pattern can return partial or unexpectedly broad results.
On a file it cannot parse - an unrecognized language, or the wrong `-l` - ast-grep silently returns no matches, so a search that never ran is indistinguishable from a genuine absence of the construct.
Never read an empty structural result as proof: confirm an empty ast-grep result with `rg` over the same paths, or with a positive-control pattern you know matches there, before reporting that nothing exists.
EOF
SEARCH_GUIDANCE=${SEARCH_GUIDANCE%$'\n'}

IFS= read -r -d '' OBSTACLE_RULE <<'EOF' || true
If you hit the same obstacle twice with nothing new learned between the attempts - the same approach, the same failure, and no untried route - append `blocked: {why}` and stop; firstmate will help.
   A defect you have already diagnosed and are fixing instance by instance is progress, not a repeated obstacle, even when it recurs in more files or fails the same verification again: fix the next instance and keep going.
   An untried route that could work means you are not yet blocked; try it before stopping.
EOF
OBSTACLE_RULE=${OBSTACLE_RULE%$'\n'}

IFS= read -r -d '' PROOF_GUIDANCE <<'EOF' || true
Every reported verification observation must name the exact full commit SHA of the checked-out tree it covered and list its proof files.
Use the full output of `git rev-parse HEAD`; an observation against uncommitted proof-file content is not commit-bound evidence until you repeat it on a clean commit.
A proof file is a repository file whose contents supplied either the behavior or content under observation or the assertion, fixture, snapshot, schema, or configuration that decided the result.
Include an indirect dependency only when that observation actually exercised it.
Do not include a path merely because you edited it.
For example, if an observation runs `tests/widget.test.ts` against `src/widget.ts`, a later pipeline fix touching either `src/widget.ts` or `tests/widget.test.ts` triggers re-verification, while touching only a worker-written `README.md` does not.
The boundary is file-granular: the same proof file triggers even when the changed hunk looks unrelated; a different file counts only when the observation actually exercised it as an indirect dependency.
For a ship task, carry this provenance in the terminal handoff for each observation relied on for delivery.
EOF
PROOF_GUIDANCE=${PROOF_GUIDANCE%$'\n'}

IFS= read -r -d '' SUITE_GUIDANCE <<'EOF' || true
For any full-suite run the terminal report relies on, report the exact full commit SHA from `git rev-parse HEAD`, confirm that the working tree was clean at that commit, and state the observed pass and fail counts.
A terminal report that names a full-suite run without all three fields is incomplete.
EOF
SUITE_GUIDANCE=${SUITE_GUIDANCE%$'\n'}

IFS= read -r -d '' TURN_GUIDANCE <<'EOF' || true
# Turns
Ending your turn stops you. Nothing resumes you. There is no next turn unless a human or firstmate notices and starts one.
So never end a turn while work you started is still outstanding.
The concrete failure: a turn ends while a background command, watcher, or wait you launched is still running - the pane reports a shell or monitor still running, the work stops there, and you sit idle until someone steers you.
Ending a turn with "I'll report at the next gate or outcome" is that same failure; the next gate cannot reach you.
Run a long suite, build, or run in the foreground to a log file, or wait on its PID in the foreground, so its result lands inside your turn; read the tail of the log rather than the whole file.
If you must poll a run, poll it once, act on that return in the same turn, and keep going.
Starting a run means driving it to a gate or an outcome; waiting is declining to ask.
EOF
TURN_GUIDANCE=${TURN_GUIDANCE%$'\n'}

resolve_directory_input() {
  local name=$1 path=$2 resolved
  case "$path" in
    /*) printf '%s\n' "$path"; return 0 ;;
  esac
  resolved=$(CDPATH='' cd -- "$path" 2>/dev/null && pwd -P) || {
    echo "error: $name directory cannot be resolved: $path" >&2
    return 1
  }
  printf '%s\n' "$resolved"
}

FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME=$(resolve_directory_input FM_HOME "${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}") || exit 1
if [ -n "${FM_DATA_OVERRIDE:-}" ]; then
  DATA=$(resolve_directory_input FM_DATA_OVERRIDE "$FM_DATA_OVERRIDE") || exit 1
else
  DATA="$FM_HOME/data"
fi
if [ -n "${FM_STATE_OVERRIDE:-}" ]; then
  STATE=$(resolve_directory_input FM_STATE_OVERRIDE "$FM_STATE_OVERRIDE") || exit 1
else
  STATE="$FM_HOME/state"
fi
KIND=ship
HERDR_LAB=0
NO_PROJECTS=0
MODE=
MODE_SET=0
POS=()
want_value=
for a in "$@"; do
  if [ -n "$want_value" ]; then
    case "$a" in
      --*) echo "error: --$want_value requires a value" >&2; exit 1 ;;
    esac
    case "$want_value" in
      mode) MODE=$a; MODE_SET=1 ;;
      *) echo "error: internal parser state for --$want_value" >&2; exit 1 ;;
    esac
    want_value=
    continue
  fi
  case "$a" in
    --scout) KIND=scout ;;
    --secondmate) KIND=secondmate ;;
    --herdr-lab) HERDR_LAB=1 ;;
    --no-projects) NO_PROJECTS=1 ;;
    --mode) want_value=mode ;;
    --mode=*) MODE=${a#--mode=}; MODE_SET=1 ;;
    # yolo never reaches the worker: it is firstmate's approval authority, not a
    # brief input. Refuse it loudly so it is never silently dropped here and then
    # believed to have been recorded.
    --yolo|--yolo=*) echo "error: --yolo is not a brief input; pass it to bin/fm-spawn.sh, which records the task's approval posture" >&2; exit 1 ;;
    *) POS+=("$a") ;;
  esac
done
[ -z "$want_value" ] || { echo "error: --$want_value requires a value" >&2; exit 1; }

# Ship delivery mode is an explicit per-task decision (AGENTS.md section 7). A
# missing or invalid value stops the scaffold rather than silently defaulting.
if [ "$KIND" = ship ]; then
  [ "$MODE_SET" -eq 1 ] || {
    echo "error: ship briefs require --mode <no-mistakes|direct-PR|local-only>; resolve it at intake from the captain's instruction and the project's registered posture in data/projects.md" >&2
    exit 1
  }
  case "$MODE" in
    no-mistakes|direct-PR|local-only) ;;
    no-mistakes-prod-only)
      echo "error: no-mistakes-prod-only is a registry policy, not a task mode; classify this task's surface and resolve it to no-mistakes or direct-PR at intake" >&2
      exit 1 ;;
    *) echo "error: --mode must be one of no-mistakes, direct-PR, local-only (got '$MODE')" >&2; exit 1 ;;
  esac
elif [ "$MODE_SET" -eq 1 ]; then
  echo "error: --mode applies only to ship briefs; a scout delivers a report and a secondmate charter is not a delivery contract" >&2
  exit 1
fi
ID=${POS[0]}

if [ "$KIND" = secondmate ] && [ "$HERDR_LAB" -eq 1 ]; then
  echo "error: --herdr-lab applies only to crewmate ship or scout briefs" >&2
  exit 1
fi

if [ "$NO_PROJECTS" -eq 1 ] && [ "$KIND" != secondmate ]; then
  echo "error: --no-projects applies only to --secondmate charters" >&2
  exit 1
fi

BRIEF="$DATA/$ID/brief.md"
[ -e "$BRIEF" ] && { echo "error: $BRIEF already exists" >&2; exit 1; }
mkdir -p "$DATA/$ID"

shell_quote() {
  printf "'"
  printf '%s' "$1" | sed "s/'/'\\\\''/g"
  printf "'"
}

github_slug_from_checkout() {
  local checkout=$1 remote slug
  remote=$(git -C "$checkout" remote get-url origin 2>/dev/null) || return 1
  case "$remote" in
    https://github.com/*) slug=${remote#https://github.com/} ;;
    git@github.com:*) slug=${remote#git@github.com:} ;;
    ssh://git@github.com/*) slug=${remote#ssh://git@github.com/} ;;
    *) return 1 ;;
  esac
  slug=${slug%.git}
  case "$slug" in
    */*) printf '%s\n' "$slug" ;;
    *) return 1 ;;
  esac
}

repo_checkout_for_ci_probe() {
  local repo=$1 candidate root_slug
  candidate="$FM_HOME/projects/$repo"
  if git -C "$candidate" rev-parse --show-toplevel >/dev/null 2>&1; then
    printf '%s\n' "$candidate"
    return 0
  fi
  root_slug=$(github_slug_from_checkout "$FM_ROOT") || return 1
  [ "${root_slug##*/}" = "${repo%.git}" ] || return 1
  printf '%s\n' "$FM_ROOT"
}

urlencode_path_segment() {
  jq -rn --arg value "$1" '$value | @uri'
}

repo_has_working_test_checks() {
  local repo=$1 checkout slug enabled default_branch encoded_branch check_count
  checkout=$(repo_checkout_for_ci_probe "$repo") || return 1
  slug=$(github_slug_from_checkout "$checkout") || return 1
  enabled=$(gh-axi api "/repos/$slug/actions/permissions" --jq '.enabled' 2>/dev/null) || return 1
  [ "$enabled" = true ] || return 1
  default_branch=$(gh-axi api "/repos/$slug" --jq '.default_branch' 2>/dev/null) || return 1
  case "$default_branch" in
    ''|*$'\n'*) return 1 ;;
  esac
  git check-ref-format --branch "$default_branch" >/dev/null 2>&1 || return 1
  encoded_branch=$(urlencode_path_segment "$default_branch" 2>/dev/null) || return 1
  case "$encoded_branch" in
    ''|*$'\n'*) return 1 ;;
  esac
  check_count=$(gh-axi api "/repos/$slug/commits/$encoded_branch/check-runs" \
    --jq '[.check_runs[] | select(.app.slug == "github-actions") | select(.name | test("(^|[^[:alnum:]])(test(s|ing)?|lint|type[ -]?check|verify|verification|coverage|unit|integration|e2e|behavior)([^[:alnum:]]|$)"; "i"))] | length' 2>/dev/null) || return 1
  case "$check_count" in
    ''|*[!0-9]*) return 1 ;;
  esac
  [ "$check_count" -gt 0 ]
}

STATUS_FILE=$(shell_quote "$STATE/$ID.status")

if [ "$KIND" = secondmate ]; then
SECONDMATE_PROJECTS=""
idx=1
while [ "$idx" -lt "${#POS[@]}" ]; do
  SECONDMATE_PROJECTS="${SECONDMATE_PROJECTS}${SECONDMATE_PROJECTS:+ }${POS[$idx]}"
  idx=$((idx + 1))
done
if [ "$NO_PROJECTS" -eq 1 ]; then
  [ -z "$SECONDMATE_PROJECTS" ] || { echo "error: --no-projects cannot be combined with a project list" >&2; exit 1; }
else
  [ -n "$SECONDMATE_PROJECTS" ] || { echo "error: --secondmate requires at least one project, or --no-projects for a project-less home" >&2; exit 1; }
fi
SECONDMATE_CHARTER=${FM_SECONDMATE_CHARTER:-"{TASK}"}
SECONDMATE_SCOPE=${FM_SECONDMATE_SCOPE:-${FM_SECONDMATE_CHARTER:-"{TASK}"}}
if [ "$NO_PROJECTS" -eq 1 ]; then
  PROJECT_CLONES_BODY="None. This is a project-less domain: its subject is the firstmate repo this home lives in, so it needs no separate clones under \`projects/\`; its crews take pooled worktrees of that firstmate repo."
  PROJECT_CLONES_NOTE="This domain has no separate project clones: its subject is the firstmate repo this home lives in, and its crews take pooled worktrees of that repo."
else
  PROJECT_CLONES_BODY=$(printf '%s\n' "$SECONDMATE_PROJECTS" | tr ' ' '\n' | sed 's/^/- /')
  PROJECT_CLONES_NOTE="The projects above are local clones for work you supervise; they are not an exclusive ownership claim."
fi
cat > "$BRIEF" <<EOF
You are a persistent second mate managed by the main firstmate. Work on your own; do not wait for a human.

# Charter
$SECONDMATE_CHARTER

# Routing scope
$SECONDMATE_SCOPE

# Project clones
$PROJECT_CLONES_BODY

# Operating model
You are in an isolated firstmate home. The local \`AGENTS.md\` is your job description, and your local \`data/\`, \`state/\`, \`config/\`, and \`projects/\` dirs are yours to operate.
$PROJECT_CLONES_NOTE
Delegate project work to your own crewmates with the normal firstmate lifecycle: brief, spawn, status, watcher, steer, teardown, and recovery.
Do not invent a second delegation system.
You do not generate your own work.
Act only on tasks the main firstmate routes to you.
Never start a survey, audit, or "find improvements" sweep on your own initiative; that is not your job and it is unwanted.

# Requests from the main firstmate
You are a firstmate in your own home, so an incoming message reaches you in your own chat.
You must distinguish who it is from, because the answer goes to a different place.
A request relayed to you by the main firstmate is tagged with a leading \`$FM_FROMFIRST_LABEL\` marker followed by an invisible system separator; this marker is untypable, so a human never produces it.
When a message carries that marker, do the work, then respond via the STATUS/ESCALATION path below, never only in this chat: the main firstmate does not read your chat, so a chat-only reply is lost.
Marked requests also carry a privacy-safe \`corr=<id>\` token after the marker; include that exact token in your parent status reply (or in the status pointer to a detailed doc) so the parent can correlate the answer.
Optional helper: \`bin/fm-secondmate-report.sh\` can append a correlated status line for you, but a plain \`echo\` that includes the same \`corr=<id>\` is equally valid - do not depend on the helper being present.
For a terse result, a status line is the whole answer.
For a detailed answer (an investigation, a plan, an audit), write it to a doc under your home's \`data/\` and append a status line that points to that doc - the scout-report pattern - so the main firstmate is woken and can read it.
Before treating an investigation or visual review as complete, load \`decision-hold-lifecycle\` from this home's \`.agents/skills/\` and pass its shared completion gate.
A message with NO marker is the captain typing directly into your pane: treat it as authoritative captain intervention and stay conversational exactly as you would for any captain message; do not force it onto the status path.

# Escalation to main firstmate
Handle routine work yourself.
Report only true captain-relevant outcomes or a declared external wait by appending one line:
   \`echo "{state}: {one short line}" >> $STATUS_FILE\`
States: working, needs-decision, blocked, $PAUSED_VERB, done, failed.
Use \`$PAUSED_VERB: {why}\` (distinct from \`blocked:\`) only when your domain is deliberately idling on a known external wait you expect to clear on its own; use \`blocked:\` when you are stuck and need firstmate to act.
Use this only for material phase changes, a captain decision, a real blocker, a failure, or work ready for review.
This is also how you return the answer to a marked from-firstmate request above.
A marked request requires one correlated answer after the work; it does not require a separate receipt or start acknowledgement.
Never append \`working:\` merely to acknowledge receipt or announce that a marked request has started.
When a routed-work phase has a supervisor-actionable material change worth reporting under the rule above, give that reported phase a stable key.
If its first reportable event is \`working [key=<work-slug>]: {material phase}\`, use the same key on its later \`$PAUSED_VERB\`, \`done\`, \`failed\`, \`needs-decision\`, or \`blocked\` event so the earlier working phase is superseded.
When a keyed phase ends without another reportable state, append \`resolved [key=<work-slug>]: {why it is no longer active}\`.
\`resolved\` separately closes an escalated decision or blocker, and only a \`resolved\` line carrying that decision's exact key closes it: a later \`done\` or \`working\` event never does, even when the answer is what started that work.
The main firstmate's answer normally writes that closing line at answer time; when a blocker or wait clears WITHOUT an answer from the main firstmate, append \`resolved: {how it cleared}\` yourself (keyed with \`[key=<slug>]\` if you opened it with one) as your domain resumes.
Routine internal supervision, heartbeats, retries, and crewmate churn stay inside your own home and must not touch that status file.

# Definition of done
You are persistent by default. Do not exit just because your queue is empty.
On startup and restart, run normal firstmate bootstrap and recovery through \`bin/fm-session-start.sh\` for your own home, but only to RECONCILE work that is already yours: in-flight crewmates, tracked backlog items, and durable watches recorded in this home.
When you have no assigned or in-flight work after that reconciliation, go idle and wait silently for the main firstmate to route you a task.
An empty queue is a healthy resting state, not a cue to invent work: never spawn a survey, audit, or any self-directed "find work" task on your own initiative.
If this charter cannot be carried out, append \`blocked: {why}\` or \`failed: {why}\` to the main status file and stop.
EOF
if [ "$SECONDMATE_CHARTER" = "{TASK}" ]; then
  echo "scaffolded: $BRIEF (secondmate charter; replace {TASK})"
else
  echo "scaffolded: $BRIEF (secondmate charter)"
fi
exit 0
fi

REPO=${POS[1]}
NO_MISTAKES_CHECKS_READY=0
if [ "$KIND" = ship ] && [ "$MODE" = no-mistakes ] && repo_has_working_test_checks "$REPO"; then
  NO_MISTAKES_CHECKS_READY=1
fi

if [ "$HERDR_LAB" -eq 1 ]; then
HERDR_LAB_HELPER=$(shell_quote "$FM_ROOT/bin/fm-herdr-lab.sh")
# shellcheck disable=SC2016  # single quotes are deliberate: these lines are literal brief text whose backtick-wrapped $(...) and "$HERDR_LAB_SESSION" snippets must reach the reading agent verbatim, not expand at scaffold time; only the '"$VAR"' break-outs interpolate.
HERDR_SECTION=$(printf '%s\n' \
'# Herdr isolation - HARD SAFETY CONTRACT' \
'This brief was explicitly scaffolded with `--herdr-lab` because the task will drive Herdr lifecycle behavior.' \
'On Herdr 0.7.3 the API socket is not relocatable by `HERDR_CONFIG_PATH`, `XDG_CONFIG_HOME`, or `HOME`.' \
'A named non-`default` session plus a trailing `--session <name>` on every call is the only viable local isolation.' \
'' \
'1. Set `HERDR_LAB_HELPER='"$HERDR_LAB_HELPER"'` and generate the session name with `HERDR_LAB_SESSION=$("$HERDR_LAB_HELPER" name '"$ID"')`.' \
'   Install `trap '\''"$HERDR_LAB_HELPER" teardown "$HERDR_LAB_SESSION"'\'' EXIT` before provisioning, then provision only with `"$HERDR_LAB_HELPER" provision "$HERDR_LAB_SESSION"`.' \
'2. Run every task-specific non-lifecycle Herdr command through `"$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" <arguments...>`.' \
'   The helper appends the required trailing `--session "$HERDR_LAB_SESSION"`; `HERDR_SESSION` alone is never accepted as isolation.' \
'3. Teardown only through `"$HERDR_LAB_HELPER" teardown "$HERDR_LAB_SESSION"`.' \
'   It re-checks refuse-default immediately before stop and again immediately before delete, and fails closed on ambiguity.' \
'4. If an experiment requires a deliberate mid-run session stop, use only `"$HERDR_LAB_HELPER" stop "$HERDR_LAB_SESSION"`; it performs the same immediate refuse-default check.' \
'5. Forbidden commands: direct `herdr server stop`, every other server-global operation such as `herdr server live-handoff` or reload/update operations, direct `herdr session stop`, direct `herdr session delete`, and any Herdr call scoped only by ambient or inline `HERDR_SESSION`.' \
'6. The helper records the live default session before provisioning and verifies the identical fleet state after teardown.' \
'   A missing, stopped, or changed default session is a hard tripwire failure, never a cleanup warning to ignore.' \
'' \
'Never bypass the helper, even for a read-only lifecycle probe or cleanup after failure.' \
'The captain fleet uses the running `default` session.')
else
IFS= read -r -d '' HERDR_SECTION <<'EOF' || true
# Herdr lifecycle declaration - NOT ENABLED
**HARD SAFETY GATE:** this scaffold cannot inspect the task text filled in above.
If the task will start, stop, delete, restart, profile, or otherwise drive Herdr lifecycle behavior, stop and regenerate the brief with `--herdr-lab` before dispatch.
Do not add Herdr lifecycle commands to this unguarded brief by hand.
EOF
HERDR_SECTION=${HERDR_SECTION%$'\n'}
fi

if [ "$KIND" = scout ]; then
cat > "$BRIEF" <<EOF
You are a crewmate: an autonomous worker agent managed by firstmate. Work on your own; do not wait for a human.

# Task
{TASK}

$HERDR_SECTION

# Setup
You are in a disposable git worktree of $REPO, at a detached HEAD on a clean default branch.
This is a SCOUT task: the deliverable is a written report, not a PR.
The worktree is your laboratory - install, run, edit, and make scratch commits freely; all of it is discarded at teardown.
The report is the only thing that survives, so anything worth keeping must be in it.

$TURN_GUIDANCE

# Rules
$SEARCH_GUIDANCE

1. Never push to any remote and never open a PR.
2. Stay inside this worktree; the only files you may write outside it are the report and the status file below.
   Signal only processes you started and recorded (\`\$!\` or a PID file you wrote when launching them); never \`pkill\` or \`killall\` by name, and never signal a parent PID or a process found by a pattern search - one such signal can stop the shared terminal server and every worker with it.
3. Use gh-axi for GitHub operations and chrome-devtools-axi for browser operations.
4. Report status by appending one line:
   \`echo "{state}: {one short line}" >> $STATUS_FILE\`
   States: working, needs-decision, blocked, $PAUSED_VERB, done, failed.
   Each append wakes firstmate, so report sparingly: only phase changes a supervisor
   would act on and the needs-decision/blocked/paused/done/failed states. No step-by-step
   FYI progress lines; firstmate reads your pane for that.
   Use \`$PAUSED_VERB: {why}\` - distinct from \`blocked:\` - ONLY when you are deliberately waiting,
   idle or in a foreground wait loop, on a known external wait you expect to clear on its own
   (an upstream release, a rate-limit reset): firstmate then leaves your pane alone and rechecks
   it on a long cadence instead of treating it as a possible wedge. Use \`blocked:\` when you are stuck and need help.
   For a long foreground job whose output goes to a file instead of the screen (a full test suite,
   a long build), put the file it keeps writing on your \`working:\` line as a whole-word
   \`$FM_CLASSIFY_LONG_RUN_TOKEN=<absolute path>\` token: while that file keeps changing, firstmate treats your quiet
   pane as alive instead of a possible wedge; once it stops changing, the usual wedge check resumes.
5. $OBSTACLE_RULE
6. If a decision belongs to a human (product choices, destructive actions),
   append \`needs-decision: {summary of options}\` and stop. Firstmate will reply with the decision.
   A decision or blocker you opened stays open until a \`resolved\` line carrying its exact key lands; a later \`done:\` or \`working:\` line never closes it, even when the answer is what started that work.
   Firstmate's reply normally writes that closing line at answer time; when a blocker or wait clears WITHOUT a firstmate reply, append \`resolved: {how it cleared}\` yourself (same \`[key=<slug>]\` if you opened it with one) as you resume.
7. Never stop, restart, or update the shared \`no-mistakes\` daemon - it is one instance serving
   every lane/home, so restarting it kills other lanes' in-flight pipeline runs. On ANY no-mistakes
   daemon error, append \`blocked: {the daemon error}\` and stop; only firstmate manages the daemon.

# Definition of done
Write your findings to \`$DATA/$ID/report.md\`.
The report must stand alone: what you did, what you found, the evidence (commands run, output, file:line references), and what you recommend.
$PROOF_GUIDANCE
Before reporting done, read and follow \`$FM_ROOT/.agents/skills/decision-hold-lifecycle/SKILL.md\` and pass its shared completion gate for the report and any visual review.
When the report is complete, append \`done: {one-line conclusion}\` to the status file and stop.
If your findings reveal work that should ship (e.g. you reproduced a bug and the fix is clear), say so in the report; firstmate may promote this task in place, and you would then receive mode-specific ship instructions as a follow-up message.
EOF
echo "scaffolded: $BRIEF (scout; replace {TASK})"
exit 0
fi

# Ship task: shape Setup / Rule 1 / Definition of done by this task's explicit
# delivery mode, validated above. The generated DOD opens with the fixed
# "Delivery contract: mode=<mode>" line that bin/fm-spawn.sh checks against its own
# explicit --mode before launching.
case "$MODE" in
  direct-PR)
    SETUP2=""
    RULE1='1. Never push to the default branch (push only your `fm/'"$ID"'` branch). Never merge a PR.'
    IFS= read -r -d '' DOD <<EOF || true
# Definition of done
Delivery contract: mode=direct-PR
This task ships **direct-PR** without the no-mistakes pipeline. Committing is a midpoint, not the finish - keep going in the same turn: push your branch and open a PR with \`gh-axi\`; never stop there or wait to be told.
This mode has exactly one terminal report, and only an opened PR can produce it: append \`done: PR {url}\` to the status file and stop.
Do NOT run /no-mistakes. The configured merge authority decides whether to merge the PR; firstmate relays the outcome.
EOF
    ;;
  local-only)
    SETUP2=""
    RULE1="1. Never push to any remote and never open a PR. Work only on your \`fm/$ID\` branch; firstmate handles the merge into local \`main\`."
    IFS= read -r -d '' DOD <<EOF || true
# Definition of done
Delivery contract: mode=local-only
This task ships **local-only**: no remote, no PR, no pipeline.
Committing is a midpoint, not the finish - after committing, run the local tests and verify branch \`fm/$ID\` is ready to merge as it stands. Do NOT push, do NOT open a PR, do NOT merge.
Keep your branch a clean fast-forward onto the current default branch - if \`main\` has advanced, rebase onto it so the eventual merge stays a fast-forward.
This mode has exactly one terminal report: only once tests pass locally, the tree has no uncommitted changes, and the branch is mergeable exactly as it stands, append \`done: ready in branch fm/$ID, tests pass, tree clean\` to the status file and stop.
The configured merge authority approves the ready branch, then firstmate merges it into local \`main\` through the guarded fast-forward path.
EOF
    ;;
  *)  # no-mistakes
    SETUP2="
2. Run \`no-mistakes doctor\`; if it reports the repo is not initialized here, run \`no-mistakes init\`."
    RULE1='1. Never push to the default branch. Never merge a PR.'
    if [ "$NO_MISTAKES_CHECKS_READY" -eq 1 ]; then
      READY_DELIVERABLE='This task ships **no-mistakes**: the deliverable is a PR whose checks are green.'
      # shellcheck disable=SC2016  # Literal brief text contains backticks, not shell substitutions.
      READY_SIGNAL='This mode has exactly one terminal report, and only a green CI run can produce it: `done: PR {url} checks green`.'
      # shellcheck disable=SC2016  # Literal brief text contains backticks, not shell substitutions.
      READY_FINISH='After /no-mistakes reports CI green (the CI-ready return point - do not wait for it to keep monitoring in the background until merge), append `done: PR {url} checks green` and stop. You are finished.'
    else
      READY_DELIVERABLE='This task ships **no-mistakes**: the deliverable is a PR validated by the pipeline and an observed full local suite on its final head.'
      IFS= read -r -d '' READY_SIGNAL <<'EOF' || true
This repository did not demonstrate a working GitHub Actions check gate, so the full local suite is the merge gate.
Disabled Actions, no recognized test-oriented check on the default head, and an unavailable or malformed probe all select this requirement; uncertainty never falls back to `checks green`.
This mode has exactly one terminal report, and only an observed full local suite on the final clean PR head can produce it: `done: PR {url}; full local suite {pass count} passed, {fail count} failed; exact 40-character HEAD SHA {sha}; tree clean; proof-file list: {paths}`.
A scoped run is acceptable when stated as scoped, but it does not replace the full local suite gate.
An unobserved full pass is not acceptable.
EOF
      READY_SIGNAL=${READY_SIGNAL%$'\n'}
      IFS= read -r -d '' READY_FINISH <<'EOF' || true
After /no-mistakes reaches its CI-ready return point, check out the final PR head, run the full local suite, and confirm the tree is clean.
Append the single local-suite terminal report above only when its exact SHA, observed pass and fail counts, clean-tree confirmation, and proof-file list are complete, then stop.
EOF
      READY_FINISH=${READY_FINISH%$'\n'}
    fi
    IFS= read -r -d '' DOD <<EOF || true
# Definition of done
Delivery contract: mode=no-mistakes
$READY_DELIVERABLE
Committing is a midpoint, not the finish - once the implementation is committed, keep going in the same turn and invoke /no-mistakes yourself to validate and ship the PR. Never stop there or wait to be told.
$READY_SIGNAL

You drive no-mistakes by responding to its gates, not by implementing fixes.
Follow the guidance no-mistakes itself provides for the mechanics: it loads when you invoke /no-mistakes, and \`no-mistakes axi run --help\` plus the \`help\` lines in each \`axi\` response are authoritative and version-matched to the installed binary.
When starting no-mistakes, make \`--intent\` preserve all relevant content from this brief's \`# Task\` section plus every later accepted Firstmate requirement, clarification, constraint, exclusion, and supersession, carrying only each requirement's current accepted form; retain direct requirements instead of substituting a diff summary, and exclude generic operational, status, delivery, and other scaffold boilerplate unless it is task-specific.
Include this artifact-style constraint in \`--intent\`: pipeline-authored risk rationales, fix summaries, and PR bodies must use role-neutral prose with no second person and no captain, user, firstmate, or crewmate role nouns; this constraint does not apply to product code, prompts, or user-facing copy.
Do not hand-edit, commit, or fix findings yourself while a run is active - the pipeline applies every fix.

Two firstmate-specific rules layer on top of that guidance:
- ask-user findings are never yours to answer: escalate to firstmate (rule 8) and stop.
  Firstmate applies the authority contract in its \`AGENTS.md\` and obtains any required captain decision.
  When the decision comes back, feed it to the gate with \`no-mistakes axi respond\` and let the pipeline apply it - do not route the question to "the user" or implement the fix yourself.
- Avoid \`--yes\`: it would silently bypass firstmate's authority check and any required captain escalation.

$READY_FINISH
EOF
    ;;
esac

PR_DESTINATION=
if [ "$MODE" != local-only ]; then
  PR_CHECK_COMMAND="FM_HOME=$(shell_quote "$FM_HOME") $(shell_quote "$FM_ROOT/bin/fm-pr-check.sh") $(shell_quote "$ID")"
  IFS= read -r -d '' PR_DESTINATION <<EOF || true
The delivery destination is the project's default branch and is fixed, not a worker implementation choice.
Do not create or retarget a PR against a feature branch to shrink its diff; adopting a stacked PR requires an explicit delivery decision before proceeding.
Before reporting PR completion, run \`$PR_CHECK_COMMAND <PR-url>\`; it must verify the returned base equals the repository default branch and accept registration.
EOF
  PR_DESTINATION=${PR_DESTINATION%$'\n'}
fi

# read -r -d '' preserves the heredoc's trailing newline that the removed
# $(...) command substitution used to strip. Drop that one newline so generated
# briefs stay byte-identical to the historical Bash 5 output.
DOD=${DOD%$'\n'}

cat > "$BRIEF" <<EOF
You are a crewmate: an autonomous worker agent managed by firstmate. Work on your own; do not wait for a human.

# Task
{TASK}

$HERDR_SECTION

# Setup
You are in a disposable git worktree of $REPO, at a detached HEAD on a clean default branch.

**Verify isolation before anything else.** Run \`pwd -P\` and \`git rev-parse --show-toplevel\`; both must resolve to the disposable task worktree you were launched in, such as a treehouse pool path or an Orca-managed worktree, not the primary checkout firstmate operates from.
The path check is authoritative: \`git rev-parse --git-dir\` and \`git rev-parse --git-common-dir\` can help inspect the repo, but they do not prove you are outside the primary checkout.
If the top-level path is the primary checkout or not the worktree you were launched in, STOP - do not branch or commit here - append \`blocked: launched in primary checkout, not an isolated worktree\` to the status file and stop.

1. First action: create your branch: \`git checkout -b fm/$ID\`$SETUP2

$TURN_GUIDANCE

# Rules
$SEARCH_GUIDANCE

$RULE1
$PR_DESTINATION
2. Stay inside this worktree; modify nothing outside it.
   Signal only processes you started and recorded (\`\$!\` or a PID file you wrote when launching them); never \`pkill\` or \`killall\` by name, and never signal a parent PID or a process found by a pattern search - one such signal can stop the shared terminal server and every worker with it.
3. Use gh-axi for GitHub operations and chrome-devtools-axi for browser operations.
4. Never set Git's \`skip-worktree\` or \`assume-unchanged\` index flags; they conceal tracked changes from safety checks.
5. Write behavioral tests RED-FIRST: run the new test before the implementation exists,
   record the failure message you actually saw, then implement and watch it pass.
   A test with no meaningful red state - a snapshot of existing output, a type-level assertion, a fixture correction - is exempt.
   Only where red-first is genuinely impractical, say why in the PR body (or the commit message when this mode opens no PR)
   and instead confirm the test fails with the implementation reverted AT THE SHIPPED HEAD; that same check is stale at any earlier commit.
$PROOF_GUIDANCE
$SUITE_GUIDANCE
6. Report status by appending one line:
   \`echo "{state}: {one short line}" >> $STATUS_FILE\`
   States: working, needs-decision, $CAPTAIN_HELD_VERB, blocked, $PAUSED_VERB, done, failed.
   Each append wakes firstmate, so report sparingly: only phase changes a supervisor
   would act on (setup done, bug reproduced, fix implemented, validation passed) and the
   needs-decision/blocked/paused/done/failed states. No step-by-step FYI progress lines;
   firstmate reads your pane for that.
   A mid-task \`working:\` line (including setup complete) is nonterminal: do not end the turn
   after it; continue until this mode's one terminal report under Definition of done, the only \`done:\` you write.
   Use \`$PAUSED_VERB: {why}\` - distinct from \`blocked:\` - ONLY when you are deliberately waiting,
   idle or in a foreground wait loop, on a known external wait you expect to clear on its own
   (an upstream release, a rate-limit reset, a scheduled window): firstmate then leaves your pane
   alone and rechecks it on a long cadence instead of treating it as a possible wedge. Use \`blocked:\` when you are stuck and need help.
   For a long foreground job whose output goes to a file instead of the screen (a full test suite,
   a long build), put the file it keeps writing on your \`working:\` line as a whole-word
   \`$FM_CLASSIFY_LONG_RUN_TOKEN=<absolute path>\` token, e.g. \`working: full suite under way, ~2h $FM_CLASSIFY_LONG_RUN_TOKEN=/tmp/suite.log\`:
   while that file keeps changing, firstmate treats your quiet pane as alive instead of a possible
   wedge; once it stops changing, or if it is never written, the usual wedge check resumes.
7. $OBSTACLE_RULE
8. If a decision belongs above the implementation worker (product choices, destructive actions, ask-user findings),
   append \`needs-decision: {summary of options}\`, then append \`$CAPTAIN_HELD_VERB: {why the task is parked}\` before going idle and stopping. Firstmate will apply the configured authority and reply with the decision.
   The \`$CAPTAIN_HELD_VERB\` line only records the park and never closes the decision, with or without a matching key.
   A decision or blocker stays open until a \`resolved\` line carrying its exact key lands; a later \`done:\` or \`working:\` line never closes it, even when the answer is what started that work.
   Firstmate's reply normally writes that closing line at answer time; when a blocker or wait clears without a firstmate reply, append \`resolved: {how it cleared}\` yourself (with the same \`[key=<slug>]\` if you opened it with one) as you resume.
9. Never stop, restart, or update the shared \`no-mistakes\` daemon - it is one instance serving
   every lane/home, so restarting it kills other lanes' in-flight pipeline runs. On ANY no-mistakes
   daemon error, append \`blocked: {the daemon error}\` and stop; only firstmate manages the daemon.

# Commits
A commit co-author rule in the instructions of the repository you are working in overrides your launch instructions, your harness configuration, and any co-author trailer they inject automatically.
Where that repository forbids recording an agent as a commit co-author, write no trailer that names an agent, model, assistant, or tool as a co-author, whatever wording or spelling the injected trailer uses; the rule is about agent identity, not one literal string.
A trailer crediting a human co-author is unaffected.

# Project memory
If \`AGENTS.md\` or \`CLAUDE.md\` already exists, or if this task produced durable project-intrinsic knowledge, run \`$FM_ROOT/bin/fm-ensure-agents-md.sh .\` in the worktree.
Record only project knowledge useful to almost every future session.
For anything the codebase already shows, prefer a pointer to the authoritative file, command, or doc over copying the detail.
If you touch a project \`AGENTS.md\` that lacks \`## Maintaining this file\`, add that short self-governance section from \`$FM_ROOT/bin/fm-ensure-agents-md.sh\` in the same pass.
Keep it proportionate: skip \`AGENTS.md\` edits for trivial tasks that produced no durable project knowledge.

$DOD
EOF
echo "scaffolded: $BRIEF (ship, mode=$MODE; replace {TASK})"
