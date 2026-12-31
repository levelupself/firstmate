#!/usr/bin/env bash
# Behavior tests for the pinned installers' bounded downloads.
#
# A local stub HTTP server stands in for GitHub Releases: a PATH curl shim
# rewrites each installer's pinned https://github.com URL onto the stub and
# then runs the real curl with every flag the installer passed, so the
# installer's own transfer limits are what bound the run. No real network.
# The stub trickles with sleeps, never a busy loop.
set -u

# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-install-download-tests)
INSTALLERS="fm-install-shellcheck.sh fm-install-ast-grep.sh fm-install-treehouse.sh fm-install-herdr.sh"
# A hung installer is killed after this many seconds of wall time.
WATCHDOG_SECONDS=25

REAL_CURL=$(command -v curl) || {
  printf 'skip: curl not found\n'
  exit 0
}
command -v python3 >/dev/null 2>&1 || {
  printf 'skip: python3 not found\n'
  exit 0
}

STUB_PID=
cleanup() {
  [ -n "$STUB_PID" ] && kill "$STUB_PID" 2>/dev/null
  fm_test_cleanup
}
trap cleanup EXIT

# Stub routes, chosen by the first path segment:
#   /trickle/... - promise a large body, then send one byte per 0.2s forever.
#   /flaky/...   - answer 503 on the first request for a path, then a small
#                  body that matches no pinned checksum.
#   /down/...    - always answer 503.
cat > "$TMP_ROOT/stub-server.py" <<'PY'
import http.server
import sys
import threading
import time

counts = {}
lock = threading.Lock()


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        route = self.path.split("/")[1]
        with lock:
            counts[self.path] = counts.get(self.path, 0) + 1
            seen = counts[self.path]
        if route == "trickle":
            self.send_response(200)
            self.send_header("Content-Length", "1000000")
            self.end_headers()
            try:
                while True:
                    self.wfile.write(b"x")
                    self.wfile.flush()
                    time.sleep(0.2)
            except (BrokenPipeError, ConnectionResetError):
                return
        if route == "down" or (route == "flaky" and seen == 1):
            self.send_response(503)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        body = b"not the pinned release asset\n"
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
server.daemon_threads = True
with open(sys.argv[1], "w") as port_file:
    port_file.write(str(server.server_address[1]))
server.serve_forever()
PY

python3 -I "$TMP_ROOT/stub-server.py" "$TMP_ROOT/stub-port.tmp" </dev/null >/dev/null 2>&1 &
STUB_PID=$!
for _ in $(seq 1 50); do
  [ -s "$TMP_ROOT/stub-port.tmp" ] && break
  sleep 0.1
done
STUB_PORT=$(cat "$TMP_ROOT/stub-port.tmp" 2>/dev/null)
[ -n "$STUB_PORT" ] || fail "stub server did not report a listening port"

FAKEBIN=$(fm_fakebin "$TMP_ROOT")
cat > "$FAKEBIN/curl" <<SH
#!/usr/bin/env bash
args=()
for arg in "\$@"; do
  case "\$arg" in
    https://github.com/*) arg="http://127.0.0.1:$STUB_PORT/\${FM_TEST_STUB_ROUTE:?}/\${arg#https://github.com/}" ;;
  esac
  args+=("\$arg")
done
exec "$REAL_CURL" "\${args[@]}"
SH
chmod +x "$FAKEBIN/curl"

# run_installer <installer> <route> <case-dir>: run one installer against the
# stub under a watchdog. Sets RUN_RC, RUN_ELAPSED, and RUN_OUT (combined
# output). RUN_RC is 124 when the watchdog had to kill a hung installer.
run_installer() {
  local installer=$1 route=$2 case_dir=$3 pid started
  mkdir -p "$case_dir/destination"
  started=$SECONDS
  FM_TEST_STUB_ROUTE=$route \
    FM_INSTALL_CONNECT_SECONDS=2 \
    FM_INSTALL_ATTEMPT_SECONDS=2 \
    FM_INSTALL_TOTAL_SECONDS=4 \
    PATH="$FAKEBIN:$PATH" \
    "$ROOT/bin/$installer" "$case_dir/destination" </dev/null >"$case_dir/out" 2>&1 &
  pid=$!
  while kill -0 "$pid" 2>/dev/null && [ $((SECONDS - started)) -lt "$WATCHDOG_SECONDS" ]; do
    sleep 0.2
  done
  if kill -0 "$pid" 2>/dev/null; then
    kill "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
    RUN_RC=124
  else
    wait "$pid"
    RUN_RC=$?
  fi
  RUN_ELAPSED=$((SECONDS - started))
  RUN_OUT=$(cat "$case_dir/out")
}

assert_nothing_published() {  # <case-dir> <installer>
  local leftover
  leftover=$(find "$1/destination" -mindepth 1 -print -quit)
  [ -z "$leftover" ] || fail "$2 published $leftover after a failed download"
}

test_stalled_download_is_bounded_by_elapsed_time() {
  local installer case_dir
  for installer in $INSTALLERS; do
    case_dir="$TMP_ROOT/trickle-$installer"
    run_installer "$installer" trickle "$case_dir"
    [ "$RUN_RC" -ne 124 ] \
      || fail "$installer hung on a stalled download until the ${WATCHDOG_SECONDS}s watchdog killed it; output: $RUN_OUT"
    [ "$RUN_RC" -ne 0 ] || fail "$installer reported success for a download that never completed"
    [ "$RUN_ELAPSED" -le 10 ] \
      || fail "$installer took ${RUN_ELAPSED}s against a 4s total download budget"
    assert_contains "$RUN_OUT" "timed out" "$installer did not name the timeout as the failure cause"
    assert_contains "$RUN_OUT" "4s total budget" "$installer did not state the elapsed-time budget it enforced"
    assert_nothing_published "$case_dir" "$installer"
  done
  pass "every installer abandons a stalled download within its elapsed-time budget"
}

test_transient_failure_retries_then_checksum_still_gates() {
  local installer case_dir
  for installer in $INSTALLERS; do
    case_dir="$TMP_ROOT/flaky-$installer"
    run_installer "$installer" flaky "$case_dir"
    [ "$RUN_RC" -ne 124 ] || fail "$installer hung retrying a transient failure; output: $RUN_OUT"
    assert_contains "$RUN_OUT" "attempt 1" "$installer did not retry a transient download failure"
    assert_contains "$RUN_OUT" "checksum mismatch" \
      "$installer did not reach checksum verification after a successful retry"
    assert_nothing_published "$case_dir" "$installer"
  done
  pass "every installer retries a transient failure and still refuses an unverified asset"
}

test_persistent_failure_is_bounded_in_total() {
  local installer case_dir
  for installer in $INSTALLERS; do
    case_dir="$TMP_ROOT/down-$installer"
    run_installer "$installer" down "$case_dir"
    [ "$RUN_RC" -ne 124 ] || fail "$installer retried a persistent failure until the watchdog; output: $RUN_OUT"
    [ "$RUN_RC" -ne 0 ] || fail "$installer reported success against a server that always fails"
    [ "$RUN_ELAPSED" -le 10 ] \
      || fail "$installer spent ${RUN_ELAPSED}s retrying against a 4s total download budget"
    assert_contains "$RUN_OUT" "download failed" "$installer did not report the persistent download failure"
    assert_nothing_published "$case_dir" "$installer"
  done
  pass "every installer bounds retries of a persistent failure by its total budget"
}

test_stalled_download_is_bounded_by_elapsed_time
test_transient_failure_retries_then_checksum_still_gates
test_persistent_failure_is_bounded_in_total
