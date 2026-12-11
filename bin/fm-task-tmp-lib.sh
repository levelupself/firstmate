#!/usr/bin/env bash
# Owned task temporary roots shared by spawn and teardown, independent of the
# harness/runtime. GOTMPDIR is the targeted export; TMPDIR is not changed.
#
# fm_task_tmp_create <home> <state> <id> sets TASK_TMP and TASK_TMP_OWNER.
# A private mktemp directory carries a home/state/task namespace and a random
# allocation suffix. tasktmp= and tasktmp_owner= in the task record bind it to
# that allocation; recovery keeps both, across worker incarnations. The marker
# .fm-task-owner binds version, canonical home/state, task, token, and exact path.
# fm_task_tmp_valid <root> <owner> <home> <state> <id> verifies that binding,
# refusing symlinks and noncanonical roots. Validate immediately before using a
# root for cwd-based reaping or deletion. Unmarked legacy roots are never swept.

fm_task_tmp_namespace() {  # <home> <state> <id>
  local home state
  home=$(cd -- "$1" && pwd -P) || return 1
  state=$(cd -- "$2" && pwd -P) || return 1
  printf '%s\n' "$home" "$state" "$3" | cksum | awk '{print $1}'
}

fm_task_tmp_binding() {  # <root> <owner> <home> <state> <id>
  local home state
  home=$(cd -- "$3" && pwd -P) || return 1
  state=$(cd -- "$4" && pwd -P) || return 1
  printf 'version=1\nhome=%s\nstate=%s\nid=%s\nowner=%s\nroot=%s\n' \
    "$home" "$state" "$5" "$2" "$1"
}

fm_task_tmp_valid() {  # <root> <owner> <home> <state> <id>
  local root=$1 owner=$2 namespace actual expected physical
  case "$owner" in ''|*[!a-f0-9]*) return 1 ;; esac
  [ "${#owner}" -eq 32 ] || return 1
  namespace=$(fm_task_tmp_namespace "$3" "$4" "$5") || return 1
  case "$root" in /*/fm-task-"$namespace".*) ;; *) return 1 ;; esac
  [ -d "$root" ] && [ ! -L "$root" ] || return 1
  physical=$(cd -- "$root" && pwd -P) || return 1
  [ "$physical" = "$root" ] || return 1
  [ -f "$root/.fm-task-owner" ] && [ ! -L "$root/.fm-task-owner" ] || return 1
  actual=$(cat -- "$root/.fm-task-owner") || return 1
  expected=$(fm_task_tmp_binding "$@") || return 1
  [ "$actual" = "$expected" ]
}

fm_task_tmp_create() {  # <home> <state> <id>
  local namespace base
  namespace=$(fm_task_tmp_namespace "$@") || return 1
  base=$(cd -- "${TMPDIR:-/tmp}" && pwd -P) || return 1
  TASK_TMP_OWNER=$(node -e 'process.stdout.write(require("crypto").randomBytes(16).toString("hex"))') || return 1
  TASK_TMP=$(mktemp -d "$base/fm-task-$namespace.XXXXXX") || return 1
  if ! fm_task_tmp_binding "$TASK_TMP" "$TASK_TMP_OWNER" "$@" > "$TASK_TMP/.fm-task-owner" \
      || ! mkdir "$TASK_TMP/gotmp"; then
    rm -rf -- "$TASK_TMP"
    return 1
  fi
}
