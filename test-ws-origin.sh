#!/bin/bash

# Host-side test of the terminal's cross-site WebSocket guard (H-1; README.md "tmux in the browser"): any web page the
# operator visited could open ws://localhost:<home port>/tmux/ws and type into the agent's shell, because ttyd ran
# without --check-origin and no route of the home proxy looked at the Origin. Run by test.sh like test-exec.sh; needs
# bash, python3 and the checkout - no Docker, no nginx, no ttyd. Each check FAILS if the property is removed:
#   1. the home proxy's config, rendered by Container-Root/agent/home-render.sh twice (the defaults, and every host route
#      on: the Plane board, the Board, the kanban board and its live-sync route): every server block, the 421 default
#      server included, has `if ($origin_refused) { return 403; }` at server level before its first location and its first
#      return, so no location (no proxy_pass, no websocket upgrade to ttyd) runs for a refused Origin; the http block
#      declares the maps $origin_foreign (default 1, foreign) and $origin_refused once each
#   2. the maps, evaluated the way nginx does (first matching regex in order, else the default; ~* case-insensitive) with
#      Python's re: a GET /tmux/ws websocket handshake with Origin https://evil.example (and the other foreign origins in
#      the table: another port on localhost, a look-alike host, null, a foreign site on the home port) is refused - so it
#      answers 403 and never 101; no Origin, the request's own origin, and another route of the same listener on the same
#      port (kanban.localhost -> kanban-sync.localhost) are served. A plain request (no Upgrade header) is left to its
#      route's own Origin checks and refusal pages (test-knowledge-transfer.sh, test14.sh, test18.sh, test19.sh)
#   3. the render refuses a server block without the gate: a copy of home-render.sh with one $(origin_gate) removed exits
#      non-zero and names the count; the unchanged copy, in the same place, renders
#   4. ui-start.sh's terminal start (its UI_TMUX block, run alone with start_ui recording the command): ttyd gets -O
#      (--check-origin) with both ttyd lines' option lists (1.6.x: -R/--readonly, 1.7+: -W/--writable), writable and
#      watch-only; a ttyd whose --help has no --check-origin is started without -O and a WARNING says the proxy gate
#      stands alone
# What it does not prove: a real nginx or ttyd answering - neither is on a stock Mac. In the image, test9.sh check 7
# sends the same foreign-Origin upgrade through the proxy (403, never 101) and straight to ttyd (refused).
# Uses ./scratch/test-ws-origin (gitignored).

BASE_DIR="$(cd "$(dirname "$0")" && pwd)"
D=${BASE_DIR}/scratch/test-ws-origin
rm -rf "${D:?}"
mkdir -p "${D}"
AGENT_DIR=${BASE_DIR}/Container-Root/agent

fail()
{
	echo "Test-ws-origin FAILED: $1"
	exit 1
}

render()
{
	# render <dir> [NAME=value ...]: home-render.sh into <dir>, the checkout's stylesheet, a planted gateway
	local OUT=$1
	shift
	env "$@" UI_DIR="${OUT}" HARNESS_CSS="${AGENT_DIR}/ui/harness.css" UI_HOME_GATEWAY=172.17.0.1 \
		bash "${RENDER_SCRIPT:-${AGENT_DIR}/home-render.sh}" > "${OUT}.log" 2>&1
}

# --- 1 and 2: every server block gated; the map refuses foreign origins ---
render "${D}/defaults" || fail "home-render.sh (defaults) exited non-zero: $(tail -3 "${D}/defaults.log")"
render "${D}/all-routes" UI_PLANE=true PLANE_URL=http://plane-proxy:80 KANBAN_BOARD_URL=http://kanban-board:3000 \
	|| fail "home-render.sh (every host route on) exited non-zero: $(tail -3 "${D}/all-routes.log")"
for CONF in "${D}/defaults/home/nginx.conf" "${D}/all-routes/home/nginx.conf"; do
	python3 -I - "${CONF}" << 'PY' || fail "${CONF}: see above"
import re, sys

conf = open(sys.argv[1]).read()
GATE = "if ($origin_refused) { return 403; }"

# the server blocks, by brace matching from each "server {" (comments stripped first)
text = "\n".join(l.split("#", 1)[0] if not l.lstrip().startswith("#") else "" for l in conf.splitlines())
starts = [m.end() for m in re.finditer(r"(?m)^\s*server\s*\{", text)]
if len(starts) < 2:
    sys.exit("fewer than two server blocks rendered (%d) - the parse is wrong" % len(starts))
errors = []
for start in starts:
    depth, i, top = 1, start, []
    line = []
    while depth:
        c = text[i]
        if c == "{":
            if depth == 1:
                top.append("".join(line).strip() + " {")
                line = []
            depth += 1
        elif c == "}":
            depth -= 1
            if depth == 1:
                line = []
        elif depth == 1:
            line.append(c)
            if c == ";":
                top.append("".join(line).strip())
                line = []
        i += 1
    body = text[start:i]
    name = re.search(r"server_name\s+([^;]*);", body)
    name = name.group(1).strip() if name else "?"
    # the server-level statements in order: the gate before the first location and the first return
    stmts = [s for s in top if s]
    gate_at = next((n for n, s in enumerate(stmts) if s.startswith("if ($origin_refused)")), None)
    first = next((n for n, s in enumerate(stmts) if s.startswith("location") or s.startswith("return")), len(stmts))
    if GATE not in body:
        errors.append("server %s has no Origin gate" % name)
    elif gate_at is None or gate_at > first:
        errors.append("server %s: the Origin gate is not at server level before its first location/return (%s)" % (name, stmts[:first + 1]))
if errors:
    sys.exit("\n".join(errors))

# the two maps, once each, in the http block: $origin_foreign (default 1, foreign) and $origin_refused (a foreign
# Origin on a request with an Upgrade header)
def load(src, var):
    found = re.findall(r'map "([^"]+)" \$' + var + r' \{(.*?)\n\s*\}', conf, re.S)
    if len(found) != 1 or found[0][0] != src:
        sys.exit("the map $%s (over %s) is declared %d times: %s" % (var, src, len(found), [f[0] for f in found]))
    rules = re.findall(r'^\s*(\S+|"[^"]*")\s+(\S+);\s*$', found[0][1], re.M)
    default = [v for k, v in rules if k == "default"]
    rxs = []
    for k, v in rules:
        if k == "default":
            continue
        k = k.strip('"')
        if not k.startswith("~"):
            sys.exit("map $%s entry %r is not a regex" % (var, k))
        flags = re.I if k.startswith("~*") else 0
        rxs.append((re.compile(k[2:] if flags else k[1:], flags), v))
    return default, rxs

def evaluate(default, rxs, key):
    # nginx: the first regex that matches, in order, else the default
    for rx, v in rxs:
        if rx.search(key):
            return v
    return default[0]

f_default, f_rx = load("$http_origin|$http_host", "origin_foreign")
r_default, r_rx = load("$origin_foreign|$http_upgrade", "origin_refused")
if f_default != ["1"]:
    sys.exit("the map $origin_foreign's default is %s, not 1: an Origin not matched must be foreign" % f_default)

def refused(origin, host, upgrade="websocket"):
    foreign = evaluate(f_default, f_rx, "%s|%s" % (origin, host))
    return evaluate(r_default, r_rx, "%s|%s" % (foreign, upgrade)) not in ("", "0")

# (Origin or "" for none, Host, expected refused) - each a websocket handshake (Upgrade: websocket)
CASES = [
    ("https://evil.example", "localhost:8000", True),          # the finding: a foreign site opening /tmux/ws
    ("http://evil.example", "127.0.0.1:8000", True),
    ("http://evil.example:8000", "localhost:8000", True),      # a foreign site on the home port number
    ("http://localhost:3000", "localhost:8000", True),         # another local server's page
    ("http://kanban.localhost:3000", "kanban-sync.localhost:8000", True),
    ("http://localhost:8000.evil.example", "localhost:8000", True),
    ("http://localhost.evil.example:8000", "localhost:8000", True),
    ("null", "localhost:8000", True),                          # an opaque origin (sandboxed frame, file:)
    ("http://localhost:8000", "localhost", True),              # port mismatch (Host without a port)
    ("", "localhost:8000", False),                             # no Origin: curl, the in-container clients
    ("http://localhost:8000", "localhost:8000", False),        # the page's own origin
    ("http://LOCALHOST:8000", "localhost:8000", False),
    ("http://127.0.0.1:8000", "127.0.0.1:8000", False),
    ("http://[::1]:8000", "[::1]:8000", False),
    ("http://localhost:9090", "localhost:9090", False),        # a port-forward on another local port
    ("http://devbox.example:8000", "devbox.example:8000", False),  # a UI_HOME_HOSTNAMES name, same origin
    ("http://kanban.localhost:8000", "kanban-sync.localhost:8000", False),  # the board's live sync (CORS)
    ("http://localhost:8000", "hindsight.localhost:8000", False),           # home -> a host route, same port
    ("http://chat.localhost:8000", "localhost:8000", False),
]
bad = ["websocket handshake, Origin %r Host %r: %s, expected %s" % (o, h, "refused" if refused(o, h) else "served",
       "refused" if exp else "served") for o, h, exp in CASES if refused(o, h) != exp]
# a plain HTTP request (no Upgrade) is left to its route's own checks, whatever its Origin; any Upgrade value counts
if refused("https://evil.example", "localhost:8000", upgrade=""):
    bad.append("a plain request (no Upgrade) with a foreign Origin is refused at the proxy - the routes' own refusals are bypassed")
if not refused("https://evil.example", "localhost:8000", upgrade="WebSocket"):
    bad.append("Upgrade: WebSocket (another spelling) with a foreign Origin is served")
if bad:
    sys.exit("\n".join(bad))
print("%s: %d server blocks gated before any location; a websocket handshake from %d foreign origins is refused, from %d of the harness's own served" % (
    sys.argv[1], len(starts), sum(1 for c in CASES if c[2]), sum(1 for c in CASES if not c[2])))
PY
done
echo "ok 1 - every server block of the rendered home proxy (defaults and every host route on) is Origin-gated before any location; an unmatched Origin is foreign"
echo "ok 2 - a websocket handshake to /tmux/ws with Origin https://evil.example (and every other foreign origin in the table) is refused at the proxy: 403, never a proxy_pass, never 101; the harness's own origins are served; a plain request is left to its route"

# --- 3: the render refuses a server block without the gate ---
mkdir -p "${D}/mutant"
python3 -I - "${AGENT_DIR}/home-render.sh" "${D}/mutant/home-render.sh" << 'PY' || fail "could not plant the mutant"
import sys
s = open(sys.argv[1]).read()
k = s.rfind("$(origin_gate)\n")
if k < 0:
    sys.exit("home-render.sh has no $(origin_gate) to remove")
open(sys.argv[2], "w").write(s[:k] + s[k + len("$(origin_gate)\n"):])
PY
# the control: the unchanged script, copied to the same place, renders - so the refusal below is the removed gate's
cp "${AGENT_DIR}/home-render.sh" "${D}/mutant/home-render-control.sh"
RENDER_SCRIPT="${D}/mutant/home-render-control.sh" render "${D}/mutant/control" UI_PLANE=true PLANE_URL=http://plane-proxy:80 \
	KANBAN_BOARD_URL=http://kanban-board:3000 || fail "the unchanged home-render.sh, copied beside the mutant, did not render: $(tail -3 "${D}/mutant/control.log")"
RENDER_SCRIPT="${D}/mutant/home-render.sh" render "${D}/mutant/out" UI_PLANE=true PLANE_URL=http://plane-proxy:80 \
	KANBAN_BOARD_URL=http://kanban-board:3000
RC=$?
[ "${RC}" -ne 0 ] || fail "a home-render.sh with one server block's \$(origin_gate) removed still rendered (exit 0)"
grep -q "Origin gate(s) for .* server block(s)" "${D}/mutant/out.log" || fail "the refused render does not name the count: $(tail -3 "${D}/mutant/out.log")"
echo "ok 3 - a home-render.sh that leaves one server block ungated stops the render ($(grep -o '[0-9]* Origin gate(s) for [0-9]* server block(s)' "${D}/mutant/out.log"))"

# --- 4: ttyd gets -O ---
awk '/^if \[ "\$\{UI_TMUX\}" == "true" \]; then$/ { on = 1 } on { print } on && /^fi$/ { exit }' "${AGENT_DIR}/ui-start.sh" > "${D}/tmux-block.sh"
grep -q 'start_ui tmux ttyd' "${D}/tmux-block.sh" || fail "ui-start.sh has no UI_TMUX block starting ttyd (the extraction found: $(head -2 "${D}/tmux-block.sh"))"
mkdir -p "${D}/bin"
cat > "${D}/bin/ttyd" << 'EOF'
#!/bin/bash
# test-ws-origin.sh's ttyd: --help prints the option list planted in TTYD_HELP_TEXT
[ "$1" == "--help" ] && printf '%s\n' "${TTYD_HELP_TEXT}"
exit 0
EOF
chmod +x "${D}/bin/ttyd"
HELP_16='    -R, --readonly          Do not allow clients to write to the TTY
    -O, --check-origin      Do not allow websocket connection from different origin'
HELP_17='    -W, --writable          Allow clients to write to the TTY (readonly by default)
    -O, --check-origin      Do not allow websocket connection from different origin'
HELP_NONE='    -W, --writable          Allow clients to write to the TTY (readonly by default)'
tmux_start()
{
	# tmux_start <help text> <UI_TMUX_WRITABLE>: the block run with start_ui recording the ttyd command, one word a line
	PATH="${D}/bin:${PATH}" TTYD_HELP_TEXT="$1" UI_TMUX=true UI_TMUX_WRITABLE="$2" UI_PORT_TMUX=7681 \
		UI_BACKEND_LISTEN_HOST=127.0.0.1 AGENT_DIR=/agent bash -c '
start_ui() { shift 3; printf "%s\n" "$@"; }
. "$0"' "${D}/tmux-block.sh"
}
for CASE in "16 true -R" "16 false -R" "17 true -W" "17 false -W"; do
	set -- ${CASE}
	HELP_VAR=HELP_$1
	OUT=$(tmux_start "${!HELP_VAR}" "$2")
	echo "${OUT}" | grep -qx -- '-O' || fail "ttyd ${1/1/1.}.x, UI_TMUX_WRITABLE=$2: ttyd was started without -O (--check-origin): $(echo "${OUT}" | tr '\n' ' ')"
	echo "${OUT}" | head -1 | grep -qx ttyd || fail "the recorded command is not ttyd: $(echo "${OUT}" | tr '\n' ' ')"
done
OUT=$(tmux_start "${HELP_NONE}" true)
echo "${OUT}" | grep -qx -- '-O' && fail "a ttyd with no --check-origin in its --help was given -O (it would refuse to start)"
echo "${OUT}" | grep -q "WARNING - this ttyd has no --check-origin" || fail "a ttyd without --check-origin started with no WARNING: $(echo "${OUT}" | tr '\n' ' ')"
echo "ok 4 - ui-start.sh starts ttyd with -O (--check-origin) on both ttyd lines, writable and watch-only; a ttyd without the option starts without it and a WARNING"

echo "Test-ws-origin succeeded"
