#!/usr/bin/env bash
# Report recorded task usage grouped by project, phase, and area, with cost per
# milestone and actual-vs-estimate, from the private task taxonomy map.
# Usage: fm-usage-report.sh [--json] [<id-regex>]
# bin/fm-task-taxonomy.mjs's header owns the map shape, classification
# precedence, and the fm-usage-report.v1 JSON contract; docs/task-usage.md
# owns the operator-facing behavior.
set -eu
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
case "${1:-}" in -h|--help) sed -n '2,7s/^# \{0,1\}//p' "$0"; exit 0 ;; esac
exec node "$SCRIPT_DIR/fm-task-taxonomy.mjs" report "$@"
