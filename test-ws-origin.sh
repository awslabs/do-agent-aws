#!/bin/bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0

# Host-side test of the terminal's cross-site WebSocket guard (docs/manual/ui.md "tmux in the browser"; SECURITY.md B8
# and T11): a web page the operator visits must not open ws://localhost:<home port>/tmux/ws and type into the agent's
# shell, or post to a UI. Two layers refuse it: the home proxy's same-origin gate on every server block, and ttyd's own
# origin check (-O, --check-origin), without which the terminal is not started at all. Needs bash, python3 and the
# checkout - no Docker, no nginx, no ttyd; run ./test-ws-origin.sh (it finds the checkout from its own path). Each check
# FAILS if its property is removed:
#   1. the home proxy's config, rendered by Container-Root/agent/home-render.sh twice (the defaults, and every host route
#      on: the Plane board, the Board, the kanban board and its live-sync route): every server block, the 421 default
#      server included, has the same-origin gate `if ($foreign_origin) { return 403; }` (the live-sync route,
#      kanban-sync.localhost, the board's variant `if ($sync_foreign_origin) { return 403; }`) and the websocket gate
#      `if ($origin_refused) { return 403; }`, each at server level before its first location and its first return, so
#      no location (no proxy_pass, no websocket upgrade to ttyd) runs for a refused Origin; the http block declares the
#      maps $foreign_origin and $origin_foreign (default 1, foreign) and $origin_refused once each
#   2. the maps, evaluated the way nginx does (first matching regex in order, else the default; ~* case-insensitive) with
#      Python's re: $foreign_origin refuses every request whose Origin is not the request's own (another site, another
#      port, a look-alike host, null, another route of the same listener), websocket or not, and passes no Origin and
#      the request's own (host names compare case-insensitively, the scheme is not compared); $origin_refused refuses a
#      GET /tmux/ws websocket handshake with Origin https://evil.example (and the other foreign origins in the table),
#      passes no Origin, the request's own origin and another route of the same listener on the same port, and leaves a
#      plain request (no Upgrade header) to the same-origin gate
#   3. PLANTED CONTROLS, the render's own check: copies of home-render.sh with one same-origin gate removed (the default
#      server's, a host route's, the live-sync route's variant) exit non-zero and name the block; so does a copy with a
#      host route's gate removed and its closing brace written another way ("} # <name>", which the check does not read
#      as the block's end); a copy with one $(origin_gate) removed exits non-zero and names the count; the unchanged
#      copy, in the same place, renders
#   4. ui-start.sh's terminal start (its UI_TMUX block, run alone with start_ui recording the command): ttyd gets -O
#      (--check-origin) with both ttyd lines' option lists (1.6.x: -R/--readonly, 1.7+: -W/--writable), writable and
#      watch-only; a ttyd whose --help has no --check-origin is not started at all (no start_ui) and an ERROR on stderr
#      says why. PLANTED CONTROL: a copy of ui-start.sh that starts that ttyd anyway, without -O, fails the check
# What it does not prove: a real nginx or ttyd answering - neither is on a stock Mac. In the image, test-origin-gate.sh
# sends foreign-Origin requests to every host of a live nginx with the rendered config (403), and test9.sh check 7d
# sends the foreign-Origin upgrade through the proxy (403, never 101) and straight to ttyd (refused).
# Uses ./scratch/test-ws-origin (gitignored).

BASE_DIR="$(cd "$(dirname "$0")" && pwd)"
D=${BASE_DIR}/scratch/test-ws-origin
rm -rf "${D:?}"
mkdir -p "${D}"
AGENT_DIR=${BASE_DIR}/Container-Root/agent
# every host route on: the Plane board and the Board, the kanban board and its live-sync route
ROUTES=(UI_PLANE=true PLANE_URL=http://plane-proxy:80 KANBAN_BOARD_URL=http://kanban-board:3000)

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

# --- 1 and 2: every server block gated; the maps refuse foreign origins ---
render "${D}/defaults" || fail "home-render.sh (defaults) exited non-zero: $(tail -3 "${D}/defaults.log")"
render "${D}/all-routes" "${ROUTES[@]}" || fail "home-render.sh (every host route on) exited non-zero: $(tail -3 "${D}/all-routes.log")"
# each render with the server blocks it must have, so that no check below is vacuous
for RUN in "defaults|_ localhost" "all-routes|_ localhost plane.localhost board.localhost kanban.localhost kanban-sync.localhost"; do
	CONF="${D}/${RUN%%|*}/home/nginx.conf"
	python3 -I - "${CONF}" "${RUN#*|}" << 'PY' || fail "${CONF}: see above"
import re, sys

conf, required = open(sys.argv[1]).read(), sys.argv[2].split()
SYNC_HOST = "kanban-sync.localhost"   # the board's live-sync route: the one block with the board's variant of the gate
STRICT, RELAXED, WS = "if ($foreign_origin)", "if ($sync_foreign_origin)", "if ($origin_refused)"

def tokens(text):
    # nginx's own reading of a config (ngx_conf_read_token), simplified: words - a quoted string is one, quotes and all -
    # and ";", "{" and "}"; a "#" that starts a word comments out the rest of its line
    out, i, n = [], 0, len(text)
    while i < n:
        c = text[i]
        if c.isspace():
            i += 1
        elif c == "#":
            j = text.find("\n", i)
            i = n if j < 0 else j
        elif c in ";{}":
            out.append(c)
            i += 1
        else:
            j = i + (2 if c == "\\" else 1)
            if c in "\"'":
                while j < n and text[j] != c:
                    j += 2 if text[j] == "\\" else 1
                j += 1
            else:
                while j < n and not text[j].isspace() and text[j] not in ";{}":
                    j += 2 if text[j] == "\\" else 1
            out.append(text[i:j])
            i = j
    return out

def statements(toks, i, depth):
    # the statements from toks[i] to the "}" that closes their block, each (words, its block's statements or None), and
    # the index after that "}"
    out, words = [], []
    while i < len(toks):
        t, i = toks[i], i + 1
        if t == ";":
            out.append((words, None))
            words = []
        elif t == "{":
            inner, i = statements(toks, i, depth + 1)
            out.append((words, inner))
            words = []
        elif t == "}":
            if depth == 0 or words:
                sys.exit("an unbalanced } after %r - the parse is wrong" % " ".join(words))
            return out, i
        else:
            words.append(t)
    if depth or words:
        sys.exit("the config ends inside a block or a statement - the parse is wrong")
    return out, i

top, _ = statements(tokens(conf), 0, 0)
http = [inner for words, inner in top if words == ["http"] and inner is not None]
if len(http) != 1:
    sys.exit("%d http blocks - the parse is wrong" % len(http))
servers = [inner for words, inner in http[0] if words == ["server"] and inner is not None]
# the same count read line by line: the parse saw every server block the file has
lines = len(re.findall(r"(?m)^[ \t]*server[ \t]*\{", conf))
if len(servers) < 2 or len(servers) != lines:
    sys.exit("%d server blocks parsed for %d server lines - the parse is wrong" % (len(servers), lines))

def gate(stmt, head):
    # the statement is "<head> { return 403; }"
    words, inner = stmt
    return " ".join(words) == head and inner == [(["return", "403"], None)]

def answers(stmt):
    # the statement can answer the request before the ones after it run: a location, a return, an if holding a return
    words, inner = stmt
    if words[:1] in (["location"], ["return"]):
        return True
    return words[:1] == ["if"] and not any(gate(stmt, g) for g in (STRICT, RELAXED, WS)) \
        and any(w[:1] == ["return"] for w, _ in inner or [])

errors, names = [], []
for stmts in servers:
    name = next((w[1] for w, _ in stmts if w[:1] == ["server_name"] and len(w) > 1), "?")
    names.append(name)
    first = next((k for k, s in enumerate(stmts) if answers(s)), len(stmts))
    for head, what in ((RELAXED if name == SYNC_HOST else STRICT, "same-origin gate"), (WS, "websocket gate")):
        at = next((k for k, s in enumerate(stmts) if gate(s, head)), None)
        if at is None:
            errors.append("server %s has no %s, %s { return 403; }, at server level" % (name, what, head))
        elif at > first:
            errors.append("server %s: its %s comes after its first location or return (%s)" % (name, what, " ".join(stmts[first][0])))
missing = [n for n in required if n not in names]
if missing:
    errors.append("this render has no server block for %s, so nothing here proves its gates (it has: %s)" % (", ".join(missing), ", ".join(names)))
if errors:
    sys.exit("\n".join(errors))

# the maps, once each, in the http block: $foreign_origin and $origin_foreign (default 1, foreign) and $origin_refused
# (a foreign Origin on a request with an Upgrade header)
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

s_default, s_rx = load("$http_origin|$http_host", "foreign_origin")
f_default, f_rx = load("$http_origin|$http_host", "origin_foreign")
r_default, r_rx = load("$origin_foreign|$http_upgrade", "origin_refused")
for var, default in (("foreign_origin", s_default), ("origin_foreign", f_default)):
    if default != ["1"]:
        sys.exit("the map $%s's default is %s, not 1: an Origin not matched must be foreign" % (var, default))

def refused(origin, host, upgrade="websocket"):
    # the websocket gate
    foreign = evaluate(f_default, f_rx, "%s|%s" % (origin, host))
    return evaluate(r_default, r_rx, "%s|%s" % (foreign, upgrade)) not in ("", "0")

def foreign(origin, host):
    # the same-origin gate: its map reads the Origin and the Host alone, so a websocket and a plain request alike
    return evaluate(s_default, s_rx, "%s|%s" % (origin, host)) not in ("", "0")

# (Origin or "" for none, Host, refused by $origin_refused as a websocket handshake (Upgrade: websocket), refused by
# $foreign_origin, the same-origin gate, websocket or not)
CASES = [
    ("https://evil.example", "localhost:8000", True, True),          # the finding: a foreign site opening /tmux/ws
    ("http://evil.example", "127.0.0.1:8000", True, True),
    ("http://evil.example:8000", "localhost:8000", True, True),      # a foreign site on the home port number
    ("http://localhost:3000", "localhost:8000", True, True),         # another local server's page
    ("http://kanban.localhost:3000", "kanban-sync.localhost:8000", True, True),
    ("http://localhost:8000.evil.example", "localhost:8000", True, True),
    ("http://localhost.evil.example:8000", "localhost:8000", True, True),
    ("null", "localhost:8000", True, True),                          # an opaque origin (sandboxed frame, file:)
    ("http://localhost:8000", "localhost", True, True),              # port mismatch (Host without a port)
    ("", "localhost:8000", False, False),                            # no Origin: curl, the in-container clients
    ("http://localhost:8000", "localhost:8000", False, False),       # the page's own origin
    ("http://LOCALHOST:8000", "localhost:8000", False, False),
    ("https://localhost:8000", "localhost:8000", False, False),      # the scheme is not compared (a TLS front end)
    ("http://127.0.0.1:8000", "127.0.0.1:8000", False, False),
    ("http://[::1]:8000", "[::1]:8000", False, False),
    ("http://localhost:9090", "localhost:9090", False, False),       # a port-forward on another local port
    ("http://devbox.example:8000", "devbox.example:8000", False, False),  # a UI_HOME_HOSTNAMES name, same origin
    # another route of the same listener: the websocket gate passes it, the same-origin gate refuses it (the board's
    # live sync is admitted on its own block alone, by the variant $sync_foreign_origin)
    ("http://kanban.localhost:8000", "kanban-sync.localhost:8000", False, True),
    ("http://localhost:8000", "hindsight.localhost:8000", False, True),     # home -> a host route, same port
    ("http://chat.localhost:8000", "localhost:8000", False, True),
]
def said(r):
    return "refused" if r else "passed"

bad = []
for o, h, ws, strict in CASES:
    if refused(o, h) != ws:
        bad.append("$origin_refused, websocket handshake, Origin %r Host %r: %s, expected %s" % (o, h, said(not ws), said(ws)))
    if foreign(o, h) != strict:
        bad.append("$foreign_origin, Origin %r Host %r: %s, expected %s" % (o, h, said(not strict), said(strict)))
# a plain request (no Upgrade) is not the websocket gate's: the same-origin gate refuses it when its Origin is foreign;
# any Upgrade value counts
if refused("https://evil.example", "localhost:8000", upgrade=""):
    bad.append("$origin_refused refuses a plain request (no Upgrade): it is the websocket gate, a plain request is the same-origin gate's")
if not refused("https://evil.example", "localhost:8000", upgrade="WebSocket"):
    bad.append("Upgrade: WebSocket (another spelling) with a foreign Origin passes $origin_refused")
if bad:
    sys.exit("\n".join(bad))
print("%s: %d server blocks (%s), each with both gates at server level before any location or return; of %d origins the same-origin gate refuses %d, websocket or not, the websocket gate %d" % (
    sys.argv[1], len(servers), " ".join(names), len(CASES), sum(1 for c in CASES if c[3]), sum(1 for c in CASES if c[2])))
PY
done
echo "ok 1 - every server block of the rendered home proxy (defaults and every host route on), the 421 default server included, has the same-origin gate (kanban-sync.localhost the board's variant) and the websocket gate at server level before its first location and its first return; an unmatched Origin is foreign"
echo "ok 2 - \$foreign_origin refuses every Origin but the request's own, websocket or not (another site, port or route of the listener, a look-alike, null); \$origin_refused refuses a websocket handshake to /tmux/ws from https://evil.example and every other foreign origin in the table and leaves a plain request to the same-origin gate; no Origin and the request's own pass both"

# --- 3: the render refuses a server block without either gate (PLANTED CONTROLS) ---
mkdir -p "${D}/mutant"
# the control: the unchanged script, copied to the same place, renders - so each refusal below is its removed gate's
cp "${AGENT_DIR}/home-render.sh" "${D}/mutant/home-render-control.sh"
RENDER_SCRIPT="${D}/mutant/home-render-control.sh" render "${D}/mutant/control" "${ROUTES[@]}" \
	|| fail "the unchanged home-render.sh, copied beside the mutants, did not render: $(tail -3 "${D}/mutant/control.log")"
# one same-origin gate removed: the default server's (the 421 answer), a host route's, the live-sync route's variant
N=0
for BLOCK in _ hindsight.localhost kanban-sync.localhost; do
	N=$((N + 1))
	python3 -I - "${AGENT_DIR}/home-render.sh" "${D}/mutant/strict-${N}.sh" "${BLOCK}" << 'PY' || fail "could not plant the mutant without ${BLOCK}'s same-origin gate"
import sys
s, block = open(sys.argv[1]).read(), sys.argv[3]
at = s.find("\t\tserver_name %s;\n" % block)
if at < 0:
    sys.exit("home-render.sh has no server block %s" % block)
end = s.find("\n\t}\n", at)
gate = "\t\tif (\\$%s) { return 403; }\n" % ("sync_foreign_origin" if block == "kanban-sync.localhost" else "foreign_origin")
k = s.find(gate, at)
if k < 0 or k > end:
    sys.exit("the server block %s of home-render.sh has no %r to remove" % (block, gate.strip()))
open(sys.argv[2], "w").write(s[:k] + s[k + len(gate):])
PY
	RENDER_SCRIPT="${D}/mutant/strict-${N}.sh" render "${D}/mutant/strict-${N}" "${ROUTES[@]}" \
		&& fail "a home-render.sh without ${BLOCK}'s same-origin gate still rendered (exit 0)"
	grep -q "home-render: ERROR - server block(s) without the same-origin gate" "${D}/mutant/strict-${N}.log" \
		|| fail "the render without ${BLOCK}'s same-origin gate stopped for another reason: $(tail -3 "${D}/mutant/strict-${N}.log")"
	grep -qF "nginx.conf: ${BLOCK}; " "${D}/mutant/strict-${N}.log" \
		|| fail "the refused render does not name the block ${BLOCK}: $(tail -3 "${D}/mutant/strict-${N}.log")"
done
# a host route's gate removed and its closing brace written another way: the block is still judged, and named
python3 -I - "${AGENT_DIR}/home-render.sh" "${D}/mutant/unclosed.sh" << 'PY' || fail "could not plant the mutant with hindsight.localhost's closing brace written another way"
import sys
s = open(sys.argv[1]).read()
at = s.find("\t\tserver_name hindsight.localhost;\n")
end = s.find("\n\t}\n", at)
gate = "\t\tif (\\$foreign_origin) { return 403; }\n"
k = s.find(gate, at)
if at < 0 or end < 0 or k < 0 or k > end:
    sys.exit("home-render.sh has no server block hindsight.localhost with its same-origin gate and its closing brace")
s = s[:end] + "\n\t} # hindsight.localhost\n" + s[end + len("\n\t}\n"):]
open(sys.argv[2], "w").write(s[:k] + s[k + len(gate):])
PY
RENDER_SCRIPT="${D}/mutant/unclosed.sh" render "${D}/mutant/unclosed" "${ROUTES[@]}" \
	&& fail "a home-render.sh without hindsight.localhost's same-origin gate and with its closing brace written as '} # hindsight.localhost' still rendered (exit 0)"
grep -q "home-render: ERROR - server block(s) without the same-origin gate" "${D}/mutant/unclosed.log" \
	|| fail "the render with hindsight.localhost's closing brace written another way stopped for another reason: $(tail -3 "${D}/mutant/unclosed.log")"
grep -qF "nginx.conf: hindsight.localhost (its closing brace is not written as this check reads it)" "${D}/mutant/unclosed.log" \
	|| fail "the refused render does not name the block hindsight.localhost: $(tail -3 "${D}/mutant/unclosed.log")"
# one $(origin_gate) removed: the websocket gate's count
python3 -I - "${AGENT_DIR}/home-render.sh" "${D}/mutant/home-render.sh" << 'PY' || fail "could not plant the mutant"
import sys
s = open(sys.argv[1]).read()
k = s.rfind("$(origin_gate)\n")
if k < 0:
    sys.exit("home-render.sh has no $(origin_gate) to remove")
open(sys.argv[2], "w").write(s[:k] + s[k + len("$(origin_gate)\n"):])
PY
RENDER_SCRIPT="${D}/mutant/home-render.sh" render "${D}/mutant/out" "${ROUTES[@]}"
RC=$?
[ "${RC}" -ne 0 ] || fail "a home-render.sh with one server block's \$(origin_gate) removed still rendered (exit 0)"
grep -q "Origin gate(s) for .* server block(s)" "${D}/mutant/out.log" || fail "the refused render does not name the count: $(tail -3 "${D}/mutant/out.log")"
echo "ok 3 - a home-render.sh that leaves a server block without its same-origin gate stops the render and names the block (_, hindsight.localhost, kanban-sync.localhost; hindsight.localhost also with its closing brace written another way); one without a websocket gate stops it too ($(grep -o '[0-9]* Origin gate(s) for [0-9]* server block(s)' "${D}/mutant/out.log")); the unchanged copy renders"

# --- 4: ttyd gets -O, and a ttyd without the option is not started ---
extract_tmux()
{
	# extract_tmux <ui-start.sh> <out>: its UI_TMUX block, to run alone
	awk '/^if \[ "\$\{UI_TMUX\}" == "true" \]; then$/ { on = 1 } on { print } on && /^fi$/ { exit }' "$1" > "$2"
	grep -q 'start_ui tmux ttyd' "$2" || fail "$1 has no UI_TMUX block starting ttyd (the extraction found: $(head -2 "$2"))"
}
extract_tmux "${AGENT_DIR}/ui-start.sh" "${D}/tmux-block.sh"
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
	# tmux_start <block> <help text> <UI_TMUX_WRITABLE>: the block run alone; start_ui records each start on stdout
	# ("start_ui <name>", then the command one word a line), and the block's stderr goes to ${D}/tmux.err
	PATH="${D}/bin:${PATH}" TTYD_HELP_TEXT="$2" UI_TMUX=true UI_TMUX_WRITABLE="$3" UI_PORT_TMUX=7681 \
		UI_BACKEND_LISTEN_HOST=127.0.0.1 AGENT_DIR=/agent bash -c '
start_ui() { echo "start_ui $1"; shift 3; printf "%s\n" "$@"; }
. "$0"' "$1" 2> "${D}/tmux.err"
}
for CASE in "16 true -R" "16 false -R" "17 true -W" "17 false -W"; do
	set -- ${CASE}
	HELP_VAR=HELP_$1
	OUT=$(tmux_start "${D}/tmux-block.sh" "${!HELP_VAR}" "$2")
	[ "$(echo "${OUT}" | head -2 | tr '\n' ' ')" == "start_ui tmux ttyd " ] \
		|| fail "ttyd ${1/1/1.}.x, UI_TMUX_WRITABLE=$2: the block did not start ttyd as the tmux UI: $(echo "${OUT}" | tr '\n' ' ')"
	echo "${OUT}" | grep -qx -- '-O' || fail "ttyd ${1/1/1.}.x, UI_TMUX_WRITABLE=$2: ttyd was started without -O (--check-origin): $(echo "${OUT}" | tr '\n' ' ')"
	[ -s "${D}/tmux.err" ] && fail "ttyd ${1/1/1.}.x, UI_TMUX_WRITABLE=$2: the start printed on stderr: $(cat "${D}/tmux.err")"
done
ttyd_refused()
{
	# ttyd_refused <block>: run with a ttyd whose --help has no --check-origin, the block starts nothing (no start_ui)
	# and an ERROR on stderr says why; otherwise it prints what the block did and returns 1
	local OUT
	OUT=$(tmux_start "$1" "${HELP_NONE}" true)
	if echo "${OUT}" | grep -q '^start_ui '; then
		echo "a ttyd without --check-origin was started: $(echo "${OUT}" | tr '\n' ' ')"
		return 1
	fi
	grep -q '^tmux: ERROR - not started: .*has no --check-origin option' "${D}/tmux.err" && return 0
	echo "a ttyd without --check-origin was not started, but no ERROR on stderr says why (stderr: $(tr '\n' ' ' < "${D}/tmux.err"); stdout: $(echo "${OUT}" | tr '\n' ' '))"
	return 1
}
WHY=$(ttyd_refused "${D}/tmux-block.sh") || fail "${WHY}"
# PLANTED CONTROL: a copy of ui-start.sh that starts that ttyd anyway, without -O, right after its ERROR line
python3 -I - "${AGENT_DIR}/ui-start.sh" "${D}/ui-start-control.sh" << 'PY' || fail "could not plant the ttyd control"
import re, sys
s = open(sys.argv[1]).read()
m = re.search(r'(?m)^([ \t]*)echo "tmux: ERROR - not started:.*\n', s)
if not m:
    sys.exit("ui-start.sh has no tmux ERROR line to plant the control after")
start = m.group(1) + 'start_ui tmux ttyd / ttyd -p "${UI_PORT_TMUX}" -b /tmux --url-arg ${TTYD_IFACE_ARGS} ${TTYD_MODE_ARGS} env AGENT_TMUX_SESSION_NAME="${AGENT_TMUX_SESSION_NAME:-agent}" "${AGENT_DIR}/tmux-attach.sh"\n'
open(sys.argv[2], "w").write(s[:m.end()] + start + s[m.end():])
PY
extract_tmux "${D}/ui-start-control.sh" "${D}/tmux-block-control.sh"
WHY=$(ttyd_refused "${D}/tmux-block-control.sh") && fail "PLANTED CONTROL: a ui-start.sh that starts a ttyd without --check-origin, without -O, passed the check"
echo "${WHY}" | grep -q '^a ttyd without --check-origin was started: ' || fail "PLANTED CONTROL: the check failed for another reason: ${WHY}"
echo "ok 4 - ui-start.sh starts ttyd with -O (--check-origin) on both ttyd lines, writable and watch-only; a ttyd without the option is not started and an ERROR on stderr says why (control: a copy that starts it anyway, without -O, fails)"

echo "Test-ws-origin succeeded"
