# shellcheck shell=bash
# fm-install-download-lib.sh - bounded release-asset download shared by the
# pinned installers (fm-install-shellcheck.sh, fm-install-ast-grep.sh,
# fm-install-treehouse.sh, fm-install-herdr.sh).
#
# Usage: . bin/fm-install-download-lib.sh
#   fm_install_download <label> <url> <output> <max-bytes>
#
# Every attempt is bounded by size (--max-filesize), connect time, and elapsed
# transfer time, so a stalled or trickling connection cannot hold an install
# open. A failed attempt retries with exponential backoff, and all attempts
# plus backoff together never outlive one total elapsed-time budget. Returns 0
# once <output> is fully downloaded. Otherwise prints a diagnostic prefixed by
# <label> that names the cause (timed out or failed) and the bounds it
# enforced, then returns 1. Checksum verification stays with each caller.
#
# Budgets, in seconds unless noted; the defaults tolerate slow but moving
# links, and the overrides exist for tests and unusually slow hosts:
#   FM_INSTALL_CONNECT_SECONDS  connect timeout per attempt (default 30)
#   FM_INSTALL_ATTEMPT_SECONDS  elapsed limit per attempt (default 300)
#   FM_INSTALL_TOTAL_SECONDS    elapsed limit across all attempts (default 900)
#   FM_INSTALL_ATTEMPTS         maximum attempts, a count (default 6)

fm_install_download() {
  local label=$1 url=$2 output=$3 max_bytes=$4
  local connect=${FM_INSTALL_CONNECT_SECONDS:-30}
  local per_attempt=${FM_INSTALL_ATTEMPT_SECONDS:-300}
  local total=${FM_INSTALL_TOTAL_SECONDS:-900}
  local attempts=${FM_INSTALL_ATTEMPTS:-6}
  local value deadline attempt=1 remaining limit rc outcome backoff

  for value in "$connect" "$per_attempt" "$total" "$attempts" "$max_bytes"; do
    case "$value" in
      ''|*[!0-9]*|0)
        printf '%s: download bounds must be positive integers, got %s\n' "$label" "${value:-<empty>}" >&2
        return 1
        ;;
    esac
  done

  deadline=$((SECONDS + total))
  while :; do
    remaining=$((deadline - SECONDS))
    limit=$per_attempt
    [ "$remaining" -ge "$limit" ] || limit=$remaining
    # curl reads --max-time 0 as unlimited, so never pass less than 1s.
    [ "$limit" -ge 1 ] || limit=1
    rc=0
    curl -fsSL --connect-timeout "$connect" --max-time "$limit" --max-filesize "$max_bytes" \
      "$url" -o "$output" || rc=$?
    [ "$rc" -ne 0 ] || return 0
    # curl exit 28 is its operation timeout, from either time bound.
    if [ "$rc" -eq 28 ]; then
      outcome="timed out after ${limit}s"
    else
      outcome="failed (curl exit $rc)"
    fi

    remaining=$((deadline - SECONDS))
    if [ "$attempt" -ge "$attempts" ] || [ "$remaining" -le 1 ]; then
      printf '%s: download %s for %s, attempt %s of %s (bounds: %s bytes, %ss connect, %ss per attempt, %ss total budget)\n' \
        "$label" "$outcome" "$url" "$attempt" "$attempts" "$max_bytes" "$connect" "$per_attempt" "$total" >&2
      return 1
    fi

    backoff=$((1 << (attempt - 1)))
    [ "$backoff" -lt "$remaining" ] || backoff=$((remaining - 1))
    printf '%s: download attempt %s of %s %s; retrying in %ss\n' \
      "$label" "$attempt" "$attempts" "$outcome" "$backoff" >&2
    sleep "$backoff"
    attempt=$((attempt + 1))
  done
}
