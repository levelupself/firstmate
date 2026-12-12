#!/usr/bin/env bash
# Owned task temporary roots shared by spawn and teardown, independent of the
# harness/runtime. GOTMPDIR is the targeted export; TMPDIR is not changed.
#
# fm_task_tmp_context <home> <state> captures TASK_TMP_HOME and TASK_TMP_STATE while
# those directories exist. Keep that expected identity through retirement even
# when cleanup removes the home or its temporary route directory.
# fm_task_tmp_create <home> <state> <id> captures that context and sets TASK_TMP
# and TASK_TMP_OWNER. A private mktemp root has a home/state/task namespace and
# a random suffix; tasktmp=/tasktmp_owner= bind the record to that allocation.
# The .fm-task-owner marker binds version, captured home/state, task, nonce,
# and exact path. Recovery retains the recorded path and nonce; only an absent
# owned root can be recreated with an atomic mkdir, never an unverified one.
# fm_task_tmp_valid/recover take <root> <owner> <captured-home> <captured-state>
# <id>. Validation rereads the marker and refuses symlinks/noncanonical roots
# at every destructive use. It never infers owner context from absent dirs.
# Unmarked legacy roots are never swept.

fm_task_tmp_context() {  # <home> <state>
  TASK_TMP_HOME=
  TASK_TMP_STATE=
  TASK_TMP_HOME=$(CDPATH='' cd -- "$1" && pwd -P) || return 1
  TASK_TMP_STATE=$(CDPATH='' cd -- "$2" && pwd -P) || return 1
}

fm_task_tmp_namespace() {  # <captured-home> <captured-state> <id>
  printf '%s\n' "$1" "$2" "$3" | cksum | awk '{print $1}'
}

fm_task_tmp_binding() {  # <root> <owner> <captured-home> <captured-state> <id>
  printf 'version=1\nhome=%s\nstate=%s\nid=%s\nowner=%s\nroot=%s\n' \
    "$3" "$4" "$5" "$2" "$1"
}

fm_task_tmp_shape() {  # <root> <owner> <captured-home> <captured-state> <id>
  local root=$1 owner=$2 namespace
  case "$owner" in ''|*[!a-f0-9]*) return 1 ;; esac
  [ "${#owner}" -eq 32 ] || return 1
  namespace=$(fm_task_tmp_namespace "$3" "$4" "$5") || return 1
  case "$root" in /*) ;; *) return 1 ;; esac
  case "${root##*/}" in "fm-task-$namespace".*) ;; *) return 1 ;; esac
}

fm_task_tmp_valid() {  # <root> <owner> <captured-home> <captured-state> <id>
  local root=$1 actual expected physical
  fm_task_tmp_shape "$@" || return 1
  [ -d "$root" ] && [ ! -L "$root" ] || return 1
  physical=$(CDPATH='' cd -- "$root" && pwd -P) || return 1
  [ "$physical" = "$root" ] || return 1
  [ -f "$root/.fm-task-owner" ] && [ ! -L "$root/.fm-task-owner" ] || return 1
  actual=$(cat -- "$root/.fm-task-owner") || return 1
  expected=$(fm_task_tmp_binding "$@") || return 1
  [ "$actual" = "$expected" ]
}

fm_task_tmp_recover() {  # <root> <owner> <captured-home> <captured-state> <id>
  local root=$1 parent canonical_parent
  fm_task_tmp_shape "$@" || return 1
  if [ ! -e "$root" ] && [ ! -L "$root" ]; then
    parent=${root%/*}
    [ -n "$parent" ] || parent=/
    canonical_parent=$(CDPATH='' cd -- "$parent" && pwd -P) || return 1
    [ "$canonical_parent" = "$parent" ] || return 1
    # A competing creation, including a dangling link, must not be adopted.
    mkdir -m 700 -- "$root" || return 1
    fm_task_tmp_binding "$@" > "$root/.fm-task-owner" || return 1
  fi
  fm_task_tmp_valid "$@" || return 1
  # Do not recreate a vanished parent implicitly after its validation.
  [ -d "$root/gotmp" ] || mkdir -- "$root/gotmp"
}

fm_task_tmp_create() {  # <home> <state> <id>
  local namespace base
  fm_task_tmp_context "$1" "$2" || return 1
  namespace=$(fm_task_tmp_namespace "$TASK_TMP_HOME" "$TASK_TMP_STATE" "$3") || return 1
  base=$(CDPATH='' cd -- "${TMPDIR:-/tmp}" && pwd -P) || return 1
  TASK_TMP_OWNER=$(node -e 'process.stdout.write(require("crypto").randomBytes(16).toString("hex"))') || return 1
  TASK_TMP=$(mktemp -d "${base%/}/fm-task-$namespace.XXXXXX") || return 1
  if ! fm_task_tmp_binding "$TASK_TMP" "$TASK_TMP_OWNER" "$TASK_TMP_HOME" "$TASK_TMP_STATE" "$3" > "$TASK_TMP/.fm-task-owner" \
      || ! mkdir "$TASK_TMP/gotmp"; then
    rm -rf -- "$TASK_TMP"
    return 1
  fi
}
