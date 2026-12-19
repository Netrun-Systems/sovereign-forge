#!/usr/bin/env bash
# Test scripts/mirror-from-github.sh against a throwaway Forgejo (SQLite, the image pinned in
# compose/docker-compose.forgejo.yml), a stubbed GitHub API and local file origins.
# Needs docker, git, curl, jq and python3. Nothing here reaches github.com or any real forge.
#   usage: tests/mirror-from-github.test.sh   (exit 0 = every assertion passed, 2 = could not run)
# Credentials must never appear in the argument list of any curl or git the script starts:
# PATH shims record argv, and the test requires the record to hold the expected calls (so an
# empty record cannot pass) and none of the tokens, base64 credentials or authorization headers.
# Optional, for comparing two versions of the script (for example main against a branch):
#   MIRROR_SCRIPT=/path/to/other/mirror-from-github.sh   run that script instead
#   MIRROR_TRANSCRIPT=/path/to/file                      append each scenario's exit code, log
#                                                        lines and the forge's final refs
# (timestamps, ports, paths and SHAs are normalised so two runs can be diffed).
set -Eeuo pipefail
ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
SUT=${MIRROR_SCRIPT:-$ROOT/scripts/mirror-from-github.sh}
for c in docker git curl jq python3; do command -v "$c" >/dev/null || { echo "missing $c" >&2; exit 2; }; done
# Fail fast: every assertion below depends on the script running at all.
[ -r "$SUT" ] || { echo "FATAL  cannot read $SUT" >&2; exit 2; }
if [ -z "${MIRROR_SCRIPT:-}" ] && [ ! -x "$SUT" ]; then
  echo "FATAL  $SUT is not executable (git update-index --chmod=+x)" >&2; exit 2
fi

IMAGE=$(sed -n 's/^[[:space:]]*image:[[:space:]]*\(codeberg\.org\/forgejo\/forgejo:[^[:space:]]*\).*/\1/p' "$ROOT/compose/docker-compose.forgejo.yml" | head -n1)
[ -n "$IMAGE" ] || { echo "cannot read the Forgejo image from the compose file" >&2; exit 2; }

T=$(mktemp -d)
cd "$T"  # a worktree's .git file may hold a path git cannot follow from here
CT="mirror-test-$$"
PIDS=()
cleanup() {
  local p
  for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null || true; done
  docker rm -fv "$CT" >/dev/null 2>&1 || true   # -v: the image declares a volume; do not leak one per run
  rm -rf "$T"
}
trap cleanup EXIT

pass=0 fail=0
ok() { pass=$((pass + 1)); printf 'PASS  %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf 'FAIL  %s\n' "$1"; }
expect_eq() { # expect_eq LABEL EXPECTED ACTUAL
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (expected '$2', got '$3')"; fi
}
expect_has() { # expect_has LABEL NEEDLE HAYSTACK
  if grep -qF -- "$2" <<<"$3"; then ok "$1"; else bad "$1 (missing '$2' in: $3)"; fi
}
expect_lacks() { # an empty haystack means nothing was recorded: not a pass
  if [ -z "$3" ]; then bad "$1 (nothing to inspect: empty record)"
  elif grep -qF -- "$2" <<<"$3"; then bad "$1 (found '$2')"; else ok "$1"; fi
}

# ---- throwaway forge -------------------------------------------------------------------
ADMIN=mtadmin
PASS=$(head -c 24 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 24)
docker run -d --name "$CT" -p 127.0.0.1::3000 \
  -e FORGEJO__security__INSTALL_LOCK=true -e FORGEJO__database__DB_TYPE=sqlite3 \
  -e FORGEJO__service__DISABLE_REGISTRATION=true "$IMAGE" >/dev/null
PORT=$(docker port "$CT" 3000/tcp | head -n1 | sed 's/.*://')
FORGE="http://127.0.0.1:$PORT"
for _ in $(seq 1 90); do curl -fsS "$FORGE/api/healthz" >/dev/null 2>&1 && break; sleep 1; done
curl -fsS "$FORGE/api/healthz" >/dev/null || { echo "forge did not start" >&2; exit 2; }
docker exec -u git "$CT" forgejo admin user create --admin --username "$ADMIN" --password "$PASS" \
  --email "$ADMIN@example.invalid" --must-change-password=false >/dev/null
GOOD_FORGE_TOKEN=$(docker exec -u git "$CT" forgejo admin user generate-access-token --username "$ADMIN" \
  --token-name mt --scopes all --raw)
export FORGE_TOKEN=$GOOD_FORGE_TOKEN FORGE_USER=$ADMIN
api() { curl -sS -H "Authorization: token $GOOD_FORGE_TOKEN" -H 'Content-Type: application/json' "$@"; }
api -X POST "$FORGE/api/v1/orgs" -d '{"username":"acme","visibility":"private"}' >/dev/null
fgit() { # authenticated git against the forge (setup and inspection only)
  local h; h="AUTHORIZATION: basic $(printf '%s' "$ADMIN:$GOOD_FORGE_TOKEN" | base64 | tr -d '\n')"
  GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=http.extraheader GIT_CONFIG_VALUE_0=$h git "$@"
}

# ---- GitHub side: file origins (the script clones https://github.com/..., rewritten to them) --
GHDIR="$T/gh/acme"; mkdir -p "$GHDIR"
printf '[url "file://%s/"]\n\tinsteadOf = https://github.com/\n' "$T/gh" >"$T/gitconfig"
export GIT_CONFIG_GLOBAL="$T/gitconfig"
G="git -c user.name=t -c user.email=t@example.invalid"
mkorigin() { # mkorigin NAME: bare origin with main (2 commits), branch dev, tag v1
  local n=$1 w="$T/w-$1"
  git init -q --bare -b main "$GHDIR/$n.git"
  git init -q -b main "$w"
  $G -C "$w" commit -q --allow-empty -m one
  $G -C "$w" commit -q --allow-empty -m two
  git -C "$w" branch dev
  $G -C "$w" tag v1
  git -C "$w" push -q "$GHDIR/$n.git" main dev v1
}
forge_create() { api -X POST "$FORGE/api/v1/orgs/acme/repos" -d "{\"name\":\"$1\",\"private\":true}" >/dev/null; }
for n in alpha beta gamma eps; do mkorigin "$n"; done
forge_create alpha                                   # empty on the forge: --only-existing must fill it
forge_create beta; fgit -C "$GHDIR/beta.git" push -q --mirror "$FORGE/acme/beta.git"
# beta: the forge holds a branch GitHub does not have, which a mirror push would delete
fgit -C "$GHDIR/beta.git" push -q "$FORGE/acme/beta.git" "main~1:refs/heads/forge-only" 2>/dev/null
# gamma is absent on the forge (created by a run without --only-existing); eps is absent and stays so

GH_TOKEN_OK=stub-ok-token
cat >"$T/stub.py" <<'PY'
import http.server, os, sys, urllib.parse
D = sys.argv[1]
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        want = "Bearer " + open(os.path.join(D, "token")).read()
        if self.headers.get("Authorization") != want:
            self.send_response(401); self.end_headers(); self.wfile.write(b"{}"); return
        page = int(urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)["page"][0])
        # mode (file "mode", default "ok") decides how every page after the first answers
        try: mode = open(os.path.join(D, "mode")).read().strip()
        except OSError: mode = "ok"
        status, body = 200, None
        if page >= 2 and mode != "ok":
            status, body = {"p2empty": (200, ""), "p2text": (200, "<html>bad gateway</html>"),
                            "p2obj": (200, "{}"), "p2msg": (200, '{"message":"x"}'),
                            "p2fail": (500, '{"message":"boom"}')}[mode]
        if body is None:  # page N is repos.json (N=1) or repos-N.json; any other page is an empty array
            f = os.path.join(D, "repos.json" if page == 1 else "repos-%d.json" % page)
            body = open(f).read() if os.path.exists(f) else "[]"
        self.send_response(status); self.send_header("Content-Type", "application/json"); self.end_headers()
        self.wfile.write(body.encode())
s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
open(os.path.join(D, "port"), "w").write(str(s.server_address[1]))
s.serve_forever()
PY
# A stand-in forge API that accepts only one exact token, for credentials Forgejo cannot issue.
cat >"$T/forgestub.py" <<'PY'
import http.server, os, sys
D = sys.argv[1]
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        want = "token " + open(os.path.join(D, "ftoken")).read()
        if self.headers.get("Authorization") != want:
            self.send_response(401); self.end_headers(); self.wfile.write(b"{}"); return
        open(os.path.join(D, "fhits"), "a").write(self.path + "\n")
        code = 200 if self.path in ("/api/v1/orgs/acme", "/api/v1/repos/acme/alpha") else 404
        self.send_response(code); self.send_header("Content-Type", "application/json"); self.end_headers()
        self.wfile.write(b"{}")
s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
open(os.path.join(D, "fport"), "w").write(str(s.server_address[1]))
s.serve_forever()
PY
mkdir -p "$T/stub"; printf '%s' "$GH_TOKEN_OK" >"$T/stub/token"; printf ok >"$T/stub/mode"
python3 "$T/stub.py" "$T/stub" & PIDS+=($!)
python3 "$T/forgestub.py" "$T/stub" & PIDS+=($!)
for _ in $(seq 1 50); do [ -s "$T/stub/port" ] && [ -s "$T/stub/fport" ] && break; sleep 0.1; done
STUB_PORT=$(cat "$T/stub/port")
export GITHUB_API="http://127.0.0.1:$STUB_PORT" GITHUB_TOKEN=$GH_TOKEN_OK

set_list() { # set_list name ...
  local a=() e
  for e in "$@"; do a+=("$(jq -nc --arg n "$e" '{name:$n,archived:false,private:true,description:"d"}')"); done
  printf '%s\n' "${a[@]}" | jq -sc . >"$T/stub/repos.json"
}

# argv shims: record the arguments of every curl and git the script starts, then run the real one
mkdir -p "$T/shim"
REALCURL=$(command -v curl); REALGIT=$(command -v git)
for tool in curl git; do
  real=$REALCURL; [ "$tool" = git ] && real=$REALGIT
  printf '#!/bin/sh\nprintf "%%s\\n" "$*" >>"%s/argv.log"\nexec %s "$@"\n' "$T/shim" "$real" >"$T/shim/$tool"
  chmod +x "$T/shim/$tool"
done
: >"$T/shim/argv.log"

norm() { # strip what differs between runs
  sed -E -e 's/[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z/<time>/g' -e 's/[0-9a-f]{40}/<sha>/g' \
    -e 's/[0-9a-f]{12}/<sha12>/g' -e "s#$T#<tmp>#g" -e 's/127\.0\.0\.1:[0-9]+/<host>/g'
}
# a script that loops forever on a bad listing must fail an assertion (exit 124), not hang the suite
TMO=(); ! command -v timeout >/dev/null || TMO=(timeout 120)
run() { # run LABEL ARGS...: sets OUT (stdout+stderr), RC; appends to the transcript if asked
  local label=$1; shift
  RC=0; OUT=$(cd "$T" && PATH="$T/shim:$PATH" "${TMO[@]}" bash "$SUT" --github acme --forge-url "$FORGE" --workdir "$T/work-$label" "$@" 2>&1) || RC=$?
  if [ "$RC" = 126 ] || [ "$RC" = 127 ]; then  # could not execute: every later result would be meaningless
    printf 'FATAL  mirror-from-github.sh could not be executed (rc %s): %s\n' "$RC" "$OUT" >&2; exit 2
  fi
  [ -z "${MIRROR_TRANSCRIPT:-}" ] || {
    printf '== %s rc=%s\n' "$label" "$RC"
    grep -E '^[0-9]{4}-[0-9]{2}-[0-9]{2}T' <<<"$OUT" | norm
    for n in alpha beta gamma eps; do
      printf '   forge %s: ' "$n"; fgit ls-remote "$FORGE/acme/$n.git" 2>/dev/null | norm | grep -v refs/pull | sort | tr '\n' ' ' || true; echo
    done
  } >>"$MIRROR_TRANSCRIPT"
}
forge_refs() { fgit ls-remote "$FORGE/acme/$1.git" 2>/dev/null | grep -v 'refs/pull' | awk '{print $2, $1}' | LC_ALL=C sort; }
gh_refs() { git -C "$GHDIR/$1.git" for-each-ref --format='%(refname) %(objectname)' | LC_ALL=C sort; }
repo_http() { curl -sS -o /dev/null -w '%{http_code}' -H "Authorization: token $GOOD_FORGE_TOKEN" "$FORGE/api/v1/repos/acme/$1"; }

# 0. --help prints the leading comment block and nothing else, and needs no credentials
help_checks() { # help_checks LABEL SCRIPT
  local label=$1 script=$2 out first n
  RC=0; out=$(cd "$T" && env -u GITHUB_TOKEN -u FORGE_TOKEN -u FORGE_USER bash "$script" --help 2>&1) || RC=$?
  first=$(awk '!/^#/ { print NR; exit }' "$script")   # first line of the file that is not a comment
  n=$(printf '%s\n' "$out" | wc -l)
  expect_eq "$label --help (no tokens set): exit 0" 0 "$RC"
  expect_eq "$label --help: no printed line is anything but a comment" 0 "$(grep -c -v '^#' <<<"$out" || true)"
  expect_has "$label --help: contains the usage line" "usage:" "$out"
  expect_eq "$label --help: line count equals the leading comment block, counted independently" "$((first - 2))" "$n"
  expect_eq "$label --help: last line is the last line of the comment block" "$(sed -n "$((first - 1))p" "$script")" "$(tail -n1 <<<"$out")"
}
help_checks mirror "$SUT"

# 1. --only-existing: alpha (on the forge, empty) is mirrored; eps (not on the forge) is left alone
set_list alpha eps
run only-existing --only-existing
expect_eq "only-existing: exit 0" 0 "$RC"
expect_has "only-existing: summary" "summary: listed=2 mirrored=1 skipped_archived=0 not_on_forge=1 refused=0 failed=0 dry_run=0" "$OUT"
expect_eq "only-existing: forge alpha has the branches and the tag of its origin" "$(gh_refs alpha | grep -E 'refs/(heads|tags)/')" "$(forge_refs alpha | grep -E 'refs/(heads|tags)/')"
expect_has "only-existing: dev branch and v1 tag arrived" "refs/tags/v1" "$(forge_refs alpha)"
expect_eq "only-existing: eps was not created on the forge" 404 "$(repo_http eps)"
expect_has "only-existing: eps reported as not on the forge" "not on the forge: eps" "$OUT"

# 2. a repository whose forge copy holds a branch GitHub no longer has is refused, nothing pushed
BEFORE_BETA=$(forge_refs beta)
git -C "$GHDIR/beta.git" update-ref refs/heads/dev "$(git -C "$GHDIR/beta.git" rev-parse main~1)"   # GitHub moves on
set_list beta
run refuse --only-existing
expect_eq "refusal: exit 3" 3 "$RC"
expect_has "refusal: forge-only branch named" "REFUSED beta: refs/heads/forge-only only-on-forge" "$OUT"
expect_has "refusal: summary" "refused=1 failed=0" "$OUT"
expect_eq "refusal: forge refs unchanged (the forge-only branch is still there)" "$BEFORE_BETA" "$(forge_refs beta)"

# 3. a bad GitHub token aborts before anything is touched
set_list alpha
printf '%s' wrong >"$T/stub/token"
run bad-gh --only-existing
printf '%s' "$GH_TOKEN_OK" >"$T/stub/token"
expect_eq "bad GitHub token: exit 1" 1 "$RC"
expect_has "bad GitHub token: reason" "could not list the repositories of acme on GitHub" "$OUT"

# 4. a forge credential the forge refuses is a failed repository
FORGE_TOKEN=wrong run bad-forge --only-existing
expect_eq "bad forge credential: exit 1" 1 "$RC"
expect_has "bad forge credential: HTTP 401 reported" "forge lookup of alpha returned HTTP 401" "$OUT"
expect_has "bad forge credential: failed counted" "failed=1" "$OUT"

# 5. without --only-existing a missing repository is created (POST) and mirrored
set_list gamma
run create
expect_eq "create: exit 0" 0 "$RC"
expect_has "create: summary" "mirrored=1" "$OUT"
expect_eq "create: gamma now exists on the forge" 200 "$(repo_http gamma)"
expect_eq "create: gamma's refs equal its origin" "$(gh_refs gamma | grep -E 'refs/(heads|tags)/')" "$(forge_refs gamma | grep -E 'refs/(heads|tags)/')"

# 5a. a later GitHub page that is not a JSON array is a listing error: exit 1 before anything is
#     cloned, pushed or created (the page-2 request is asserted, so the case is really reached)
argv_since() { tail -n +"$(($1 + 1))" "$T/shim/argv.log"; }
list_fails() { # list_fails LABEL MODE
  local label=$1 mode=$2 mark seg before
  set_list alpha; printf '%s' "$mode" >"$T/stub/mode"
  before=$(forge_refs alpha); mark=$(wc -l <"$T/shim/argv.log")
  run "$label" --only-existing
  printf ok >"$T/stub/mode"
  seg=$(argv_since "$mark")
  expect_eq "$label: exit 1" 1 "$RC"
  expect_has "$label: could not list the repositories" "could not list the repositories of acme on GitHub" "$OUT"
  expect_lacks "$label: no summary line" "summary:" "$OUT"
  expect_has "$label: page 2 was requested" "page=2" "$seg"
  expect_lacks "$label: nothing was cloned" "clone" "$seg"
  expect_lacks "$label: nothing was pushed" "push" "$seg"
  expect_lacks "$label: the forge API was not called" "/api/v1" "$seg"
  expect_eq "$label: forge refs unchanged" "$before" "$(forge_refs alpha)"
}
list_fails page2-empty p2empty
list_fails page2-text p2text
list_fails page2-object p2obj
list_fails page2-message p2msg
list_fails page2-500 p2fail
# positive control: a real second page is listed and used
set_list alpha; jq -nc '[{name:"beta",archived:false,private:true,description:"d"}]' >"$T/stub/repos-2.json"
run page2-ok --only-existing --dry-run
rm -f "$T/stub/repos-2.json"
expect_eq "two pages: exit 0" 0 "$RC"
expect_has "two pages: both repositories listed" "summary: listed=2 mirrored=0 skipped_archived=0 not_on_forge=0 refused=0 failed=0 dry_run=1" "$OUT"
expect_has "two pages: the page-2 repository is handled" "dry-run: would mirror acme/beta -> acme/beta" "$OUT"

# 5b. an unreachable forge (closed local port) is exit 1 with a clear line, not curl's code (7)
DEADPORT=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
DEAD="http://127.0.0.1:$DEADPORT"
set_list alpha
forge_down_case() { # forge_down_case LABEL ARGS... : sets SEG
  local label=$1 mark; shift
  mark=$(wc -l <"$T/shim/argv.log")
  run "$label" --forge-url "$DEAD" "$@"
  SEG=$(argv_since "$mark")
  expect_eq "$label: exit 1" 1 "$RC"
  expect_has "$label: the message names the forge as unreachable" "unreachable" "$OUT"
  expect_lacks "$label: nothing was cloned" "clone" "$SEG"
  expect_lacks "$label: nothing was pushed" "push" "$SEG"
}
forge_down_case down
expect_lacks "unreachable forge: no summary line" "summary:" "$OUT"
forge_down_case down-only-existing-dry --only-existing --dry-run
expect_lacks "unreachable forge, --only-existing --dry-run: no summary line" "summary:" "$OUT"
expect_lacks "unreachable forge, --only-existing --dry-run: no dry-run verdict line" "dry-run:" "$OUT"
forge_down_case down-dry --dry-run
expect_lacks "unreachable forge, --dry-run: no summary line" "summary:" "$OUT"
expect_lacks "unreachable forge, --dry-run: does not report 'would create' or 'would mirror'" "would" "$OUT"
forge_down_case down-user --owner-type user
expect_lacks "unreachable forge, user owner (repository lookup): no summary line" "summary:" "$OUT"
# --only-existing without --dry-run keeps its per-repository handling: failed, summary, exit 1
forge_down_case down-only-existing --only-existing
expect_has "unreachable forge, --only-existing: the repository is counted as failed" "failed=1" "$OUT"
expect_has "unreachable forge, --only-existing: the lookup says why" "forge unreachable (no HTTP response) looking up alpha" "$OUT"

# 6. the argv record of all the runs above
ARGV=$(cat "$T/shim/argv.log")
expect_has "argv record holds the API lookups" "/api/v1/repos/acme/alpha" "$ARGV"
expect_has "argv record holds the repository creation" "/api/v1/orgs/acme/repos" "$ARGV"
expect_has "argv record holds the GitHub listing" "/orgs/acme/repos?per_page=100" "$ARGV"
expect_has "argv record holds the clone" "clone --mirror" "$ARGV"
expect_has "argv record holds the push" "push --mirror" "$ARGV"
expect_has "argv record holds the forge ref listing" "ls-remote" "$ARGV"
B64_GH=$(printf '%s' "x-access-token:$GH_TOKEN_OK" | base64 | tr -d '\n')
B64_FG=$(printf '%s' "$ADMIN:$GOOD_FORGE_TOKEN" | base64 | tr -d '\n')
expect_lacks "GitHub token is on no argument list" "$GH_TOKEN_OK" "$ARGV"
expect_lacks "forge token is on no argument list" "$GOOD_FORGE_TOKEN" "$ARGV"
expect_lacks "the wrong tokens are on no argument list" "wrong" "$ARGV"
expect_lacks "GitHub base64 credential is on no argument list" "$B64_GH" "$ARGV"
expect_lacks "forge base64 credential is on no argument list" "$B64_FG" "$ARGV"
expect_lacks "no authorization header on any argument list" "uthorization" "$ARGV"
expect_lacks "no AUTHORIZATION header on any argument list" "UTHORIZATION" "$ARGV"

# 7. tokens with a quote, a backslash, a space and a leading dash still authenticate
#    (GitHub side: the GitHub stub; forge side: a stub that accepts exactly this token)
WGH='-a"b\c d'; WFG='-x"y\z w'
printf '%s' "$WGH" >"$T/stub/token"; printf '%s' "$WFG" >"$T/stub/ftoken"; : >"$T/stub/fhits"
set_list alpha eps
GITHUB_TOKEN=$WGH FORGE_TOKEN=$WFG run odd-tokens --only-existing --dry-run --forge-url "http://127.0.0.1:$(cat "$T/stub/fport")"
expect_eq "odd tokens, --only-existing --dry-run: exit 0" 0 "$RC"
expect_has "odd tokens: GitHub listing authenticated, alpha found on the forge" "dry-run: would mirror acme/alpha -> acme/alpha" "$OUT"
expect_has "odd tokens: eps correctly reported absent (HTTP 404)" "eps is not on the forge (HTTP 404)" "$OUT"
expect_has "odd tokens: the forge stub saw authenticated requests" "/api/v1/repos/acme/alpha" "$(cat "$T/stub/fhits")"
: >"$T/stub/fhits"
GITHUB_TOKEN=$WGH FORGE_TOKEN=$WFG run odd-tokens-owner --dry-run --forge-url "http://127.0.0.1:$(cat "$T/stub/fport")"
expect_eq "odd tokens, --dry-run (organisation lookup): exit 0" 0 "$RC"
expect_has "odd tokens: organisation lookup authenticated" "/api/v1/orgs/acme" "$(cat "$T/stub/fhits")"
printf '%s' "$GH_TOKEN_OK" >"$T/stub/token"
ARGV2=$(cat "$T/shim/argv.log")
expect_lacks "odd tokens are on no argument list" "b\\c" "$ARGV2"
expect_lacks "odd forge token is on no argument list" "y\\z" "$ARGV2"

# D8. A control character in a credential is refused up front, before curl or git is started.
#     The listener stands in for the URL a crafted token would try to make curl fetch.
mkdir -p "$T/hit"
cat >"$T/hitstub.py" <<'PY'
import http.server, os, sys
D = sys.argv[1]
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        open(os.path.join(D, "hits"), "a").write(self.path + "\n")
        self.send_response(200); self.end_headers(); self.wfile.write(b"{}")
s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
open(os.path.join(D, "port"), "w").write(str(s.server_address[1]))
s.serve_forever()
PY
python3 "$T/hitstub.py" "$T/hit" & HIT_PID=$!
PIDS+=("$HIT_PID")
for _ in $(seq 1 50); do [ -s "$T/hit/port" ] && break; sleep 0.1; done
HIT_PORT=$(cat "$T/hit/port")
LF=$'\n' CR=$'\r' TAB=$'\t'
INJECT="CTLTOKEN${LF}url = \"http://127.0.0.1:$HIT_PORT/hit\""
# curl acts on the unquoted form (the quoted one is rejected as malformed): this is the line that is fetched
INJECT_BARE="CTLTOKEN${LF}url = http://127.0.0.1:$HIT_PORT/hit"
ctl_case() { # ctl_case LABEL VARNAME VALUE
  local label=$1 var=$2 val=$3 old mark seg
  old=${!var}; : >"$T/hit/hits"; mark=$(wc -l <"$T/shim/argv.log")
  export "$var=$val"
  run "ctl-$label" --only-existing --dry-run
  export "$var=$old"
  seg=$(argv_since "$mark")
  expect_eq "control character, $label: exit 1" 1 "$RC"
  expect_has "control character, $label: the message names $var" "$var contains a control character" "$OUT"
  expect_lacks "control character, $label: the token text is not in the output" "CTLTOKEN" "$OUT"
  expect_lacks "control character, $label: the injected URL is not in the output" "/hit" "$OUT"
  expect_eq "control character, $label: no curl or git was started" none "$([ -z "$seg" ] && echo none || echo started)"
  expect_eq "control character, $label: the listener saw 0 hits" 0 "$(wc -l <"$T/hit/hits")"
}
set_list alpha
ctl_case github-lf GITHUB_TOKEN "CTLTOKEN$LF"
ctl_case github-inject GITHUB_TOKEN "$INJECT"
ctl_case github-inject-bare GITHUB_TOKEN "$INJECT_BARE"
ctl_case github-cr GITHUB_TOKEN "CTLTOKEN$CR"
ctl_case github-tab GITHUB_TOKEN "CTLTOKEN${TAB}x"
ctl_case forge-lf FORGE_TOKEN "CTLTOKEN$LF"
ctl_case forge-inject FORGE_TOKEN "$INJECT"
ctl_case forge-inject-bare FORGE_TOKEN "$INJECT_BARE"
ctl_case forge-cr FORGE_TOKEN "CTLTOKEN$CR"
ctl_case forge-tab FORGE_TOKEN "CTLTOKEN${TAB}x"
ctl_case user-lf FORGE_USER "CTLTOKEN$LF"
ctl_case user-cr FORGE_USER "CTLTOKEN$CR"
ctl_case user-inject FORGE_USER "$INJECT"

# D8 half-deploy guard: this script next to a lib.sh that predates require_single_line must fail
# loudly instead of skipping the check. The old lib.sh is the current one cut at the new function.
mkdir -p "$T/half"
awk '/^# require_single_line/ { m = 1; exit } { l[n++] = $0 } END { if (m && n > 0 && l[n-1] == "") n--; for (i = 0; i < n; i++) print l[i] }' \
  "$(dirname "$SUT")/lib.sh" >"$T/half/lib.sh"
cp "$SUT" "$T/half/mirror-from-github.sh"
mark=$(wc -l <"$T/shim/argv.log")
RC=0; OUT=$(cd "$T" && PATH="$T/shim:$PATH" bash "$T/half/mirror-from-github.sh" --github acme --forge-url "$FORGE" --workdir "$T/work-half" --only-existing --dry-run 2>&1) || RC=$?
expect_eq "half-deploy (old lib.sh): exit 1" 1 "$RC"
expect_has "half-deploy: the message says lib.sh is older" "lib.sh is older than this script; redeploy lib.sh and both scripts together" "$OUT"
expect_lacks "half-deploy: the message names no host" "127.0.0.1" "$OUT"
expect_eq "half-deploy: no curl or git was started" none "$([ -z "$(argv_since "$mark")" ] && echo none || echo started)"

# ---- the safety contract ---------------------------------------------------------------
# What the script header and diverged_refs() promise about work that exists only on the forge.
# Fixtures are built directly with git and the API, not by an earlier run of the script.
MARK8=$(wc -l <"$T/shim/argv.log")
expect_same() { # expect_same LABEL A B: equal, and not both empty (an unreadable repository is not a pass)
  if [ -z "$2" ]; then bad "$1 (nothing to compare: empty)"; else expect_eq "$1" "$2" "$3"; fi
}
raw_refs() { fgit ls-remote "$FORGE/$1.git" 2>/dev/null | LC_ALL=C sort || true; }   # OWNER/NAME; every ref, refs/pull too
branches_tags() { grep -E '^refs/(heads|tags)/' | grep -vF '^{}' || true; }
on_forge() { raw_refs "$1" | awk '{print $2, $1}' | branches_tags | LC_ALL=C sort; }
on_github() { gh_refs "$1" | branches_tags; }
s12() { git -C "$GHDIR/$1.git" rev-parse "$2" | cut -c1-12; }
w12() { git -C "$T/w-$1" rev-parse HEAD | cut -c1-12; }
commit() { $G -C "$T/w-$1" commit -q --allow-empty -m "$2"; }   # commit NAME MESSAGE, in the work tree only
to_github() { local n=$1; shift; git -C "$T/w-$n" push -q "$GHDIR/$n.git" "$@"; }
to_forge() { local n=$1; shift; fgit -C "$T/w-$n" push -q "$FORGE/acme/$n.git" "$@" 2>/dev/null; }
synced() { mkorigin "$1"; forge_create "$1"; to_forge "$1" main dev v1; }
api_code() { curl -sS -o /dev/null -w '%{http_code}' -H "Authorization: token $GOOD_FORGE_TOKEN" "$FORGE/api/v1$1"; }
seg_run() { # seg_run LABEL ARGS...: run, and set SEG to the argv lines of this run alone
  local mark; mark=$(wc -l <"$T/shim/argv.log")
  run "$@"
  SEG=$(argv_since "$mark")
}
no_writes() { # no_writes LABEL: the run in SEG sent nothing that could change the forge
  expect_lacks "$1: nothing was pushed" "push" "$SEG"
  expect_eq "$1: no API request other than GET" 0 "$(grep -cE -- '-X (POST|PUT|PATCH|DELETE)' <<<"$SEG" || true)"
}
refused_case() { # refused_case LABEL REPO REASONS ARGS...: REASONS = every refusal line, exactly
  local label=$1 repo=$2 reasons=$3 before; shift 3
  set_list "$repo"; before=$(raw_refs "acme/$repo")
  seg_run "$label" "$@"
  expect_eq "$label: exit 3" 3 "$RC"
  expect_eq "$label: exactly these refs and reasons are named" "$reasons" "$(sed -n "s/^.* REFUSED $repo: //p" <<<"$OUT")"
  expect_has "$label: summary" "mirrored=0 skipped_archived=0 not_on_forge=0 refused=1 failed=0" "$OUT"
  expect_lacks "$label: nothing was pushed" "push" "$SEG"
  expect_same "$label: every ref on the forge is unchanged" "$before" "$(raw_refs "acme/$repo")"
}

# 8. what is refused, and the exact reason
synced r-only; commit r-only forge-work; git -C "$T/w-r-only" tag forge-tag
to_forge r-only HEAD:refs/heads/forge-branch forge-tag
refused_case only-on-forge r-only "refs/heads/forge-branch only-on-forge $(w12 r-only)
refs/tags/forge-tag only-on-forge $(w12 r-only)"

synced r-shared; commit r-shared forge-work; to_forge r-shared main   # both sides have main; only the forge has this commit
refused_case forge-commit-on-shared-branch r-shared "refs/heads/main forge-commit-unknown-to-github $(w12 r-shared)"

# GitHub history rewritten by a forced push. A fresh clone never sees the old commit; a kept
# working mirror still holds it and can compare, so the same event has two reasons.
mkorigin r-rewrite; commit r-rewrite three; to_github r-rewrite main
forge_create r-rewrite; to_forge r-rewrite main dev v1
set_list r-rewrite
run rewrite-kept-mirror
expect_eq "before the rewrite: exit 0" 0 "$RC"
OLD=$(s12 r-rewrite main)
git -C "$T/w-r-rewrite" reset -q --hard HEAD~1; commit r-rewrite three-again; to_github r-rewrite +main
refused_case rewrite-fresh-clone r-rewrite "refs/heads/main forge-commit-unknown-to-github $OLD"
refused_case rewrite-kept-mirror r-rewrite "refs/heads/main forge-$OLD-not-ancestor-of-github-$(s12 r-rewrite main)"

synced r-tag; OLD=$(s12 r-tag v1)
git -C "$GHDIR/r-tag.git" update-ref refs/tags/v1 "$(git -C "$GHDIR/r-tag.git" rev-parse main~1)"
refused_case tag-moved-back r-tag "refs/tags/v1 forge-$OLD-not-ancestor-of-github-$(s12 r-tag v1)"

# GitHub's tags point at a blob and at a tree where the forge has a commit
synced r-object; git -C "$T/w-r-object" tag v2; to_forge r-object v2
git -C "$GHDIR/r-object.git" update-ref refs/tags/v1 "$(git -C "$GHDIR/r-object.git" hash-object -w --stdin <<<blob)"
git -C "$GHDIR/r-object.git" update-ref refs/tags/v2 "$(git -C "$GHDIR/r-object.git" mktree </dev/null)"
refused_case tag-not-a-commit r-object "refs/tags/v1 github-not-a-commit $(s12 r-object v1)
refs/tags/v2 github-not-a-commit $(s12 r-object v2)"

# 9. what is not refused: GitHub simply ahead, with an annotated tag on both sides
synced ff; $G -C "$T/w-ff" tag -a -m annotated v2; to_github ff v2; to_forge ff v2
commit ff three; to_github ff main
BEFORE=$(on_forge acme/ff); set_list ff
run fast-forward
expect_eq "fast-forward: exit 0" 0 "$RC"
expect_has "fast-forward: summary" "mirrored=1 skipped_archived=0 not_on_forge=0 refused=0 failed=0" "$OUT"
expect_lacks "fast-forward: the forge was behind before the run" "$(s12 ff main)" "$BEFORE"
expect_same "fast-forward: the forge now equals GitHub" "$(on_github ff)" "$(on_forge acme/ff)"

# a tag that moves forward to a descendant loses no commit, and the script allows it
mkorigin tagfwd; git -C "$T/w-tagfwd" tag -f v1 main~1 >/dev/null
forge_create tagfwd; to_forge tagfwd main dev v1   # the forge's v1 is one commit behind GitHub's
BEFORE=$(on_forge acme/tagfwd); set_list tagfwd
run tag-forward
expect_eq "tag moved forward: exit 0" 0 "$RC"
expect_has "tag moved forward: the forge's tag was behind" "refs/tags/v1 $(s12 tagfwd main~1)" "$BEFORE"
expect_has "tag moved forward: the forge's tag followed" "refs/tags/v1 $(s12 tagfwd main)" "$(on_forge acme/tagfwd)"

# 10. refs/pull: the forge's own are ignored and kept, GitHub's are not pushed
synced pulls; commit pulls feature; to_github pulls HEAD:refs/heads/feat; to_forge pulls HEAD:refs/heads/feat
for _ in $(seq 1 60); do   # the forge registers a pushed branch a moment later and refuses the request until then
  api -X POST "$FORGE/api/v1/repos/acme/pulls/pulls" -d '{"title":"t","head":"feat","base":"main"}' >/dev/null
  BEFORE=$(raw_refs acme/pulls | grep refs/pull/ || true); [ -z "$BEFORE" ] || break; sleep 0.5
done
git -C "$T/w-pulls" reset -q --hard HEAD~1; commit pulls github-pr; to_github pulls HEAD:refs/pull/7/head
git -C "$T/w-pulls" reset -q --hard HEAD~1; commit pulls three; to_github pulls main
set_list pulls
run pull-refs
expect_eq "refs/pull: the forge's own pull request is no reason to refuse (exit 0)" 0 "$RC"
expect_same "refs/pull: branches and tags equal GitHub's" "$(on_github pulls)" "$(on_forge acme/pulls)"
expect_has "refs/pull: the forge had a pull-request ref before the run" "refs/pull/1/head" "$BEFORE"
expect_same "refs/pull: the forge keeps its own and gains none from GitHub" "$BEFORE" "$(raw_refs acme/pulls | grep refs/pull/ || true)"

# 11. exit codes of mixed runs: a refusal does not stop the others, and a failure outranks a refusal
synced after; commit after three; to_github after main
set_list r-shared after
run refused-then-ok
expect_eq "one refused, one mirrored: exit 3" 3 "$RC"
expect_has "one refused, one mirrored: summary" "listed=2 mirrored=1 skipped_archived=0 not_on_forge=0 refused=1 failed=0" "$OUT"
expect_same "one refused, one mirrored: the second repository is up to date" "$(on_github after)" "$(on_forge acme/after)"
forge_create no-origin   # on the forge but not on GitHub's side: the clone fails
set_list no-origin r-shared
run failed-and-refused
expect_eq "one failed, one refused: exit 1" 1 "$RC"
expect_has "one failed, one refused: summary" "mirrored=0 skipped_archived=0 not_on_forge=0 refused=1 failed=1" "$OUT"
expect_has "one failed, one refused: the refused one is named" "refused repositories: r-shared" "$OUT"
expect_has "one failed, one refused: the failed one is named" "failed repositories: no-origin" "$OUT"

# 12. --only-existing and --dry-run create nothing, not even the organisation
set_list alpha
seg_run only-existing-no-org --only-existing --forge-owner absent-org
expect_eq "--only-existing, organisation absent: exit 0" 0 "$RC"
expect_has "--only-existing, organisation absent: summary" "mirrored=0 skipped_archived=0 not_on_forge=1 refused=0 failed=0" "$OUT"
no_writes "--only-existing, organisation absent"
expect_eq "--only-existing: the organisation was not created" 404 "$(api_code /orgs/absent-org)"
set_list r-shared eps
BEFORE=$(raw_refs acme/r-shared)
seg_run dry-run --dry-run
expect_eq "--dry-run: exit 0" 0 "$RC"
expect_has "--dry-run: summary" "listed=2 mirrored=0 skipped_archived=0 not_on_forge=0 refused=0 failed=0 dry_run=1" "$OUT"
no_writes "--dry-run"
expect_eq "--dry-run: the missing repository was not created" 404 "$(repo_http eps)"
seg_run dry-run-overwrite --dry-run --overwrite-forge
expect_eq "--dry-run --overwrite-forge: exit 0" 0 "$RC"
no_writes "--dry-run --overwrite-forge"
expect_same "--dry-run, with and without --overwrite-forge: forge refs unchanged" "$BEFORE" "$(raw_refs acme/r-shared)"
seg_run dry-run-no-org --dry-run --forge-owner absent-org
expect_eq "--dry-run, organisation absent: exit 0" 0 "$RC"
expect_has "--dry-run, organisation absent: says what it would do" "dry-run: would create forge org absent-org" "$OUT"
no_writes "--dry-run, organisation absent"
expect_eq "--dry-run: the organisation was not created" 404 "$(api_code /orgs/absent-org)"
# control: without either option the organisation and the repository are created
set_list eps
run org-created --forge-owner absent-org
expect_has "control, neither option: the organisation is created" "created forge org absent-org (private)" "$OUT"
expect_eq "control, neither option: the repository is created in it" 200 "$(api_code /repos/absent-org/eps)"

# 13. --overwrite-forge is the way past a refusal: forge-only refs go, rewritten history lands
overwrite_case() { # overwrite_case REPO ARGS...
  local n=$1 old new; shift
  synced "$n"; commit "$n" forge-work; to_forge "$n" HEAD:refs/heads/forge-branch
  new=$(w12 "$n") old=$(s12 "$n" main)   # dev and v1 keep the old main on GitHub, so it can be compared
  git -C "$T/w-$n" reset -q --hard HEAD~2; commit "$n" rewritten; to_github "$n" +main
  refused_case "$n, without the flag" "$n" "refs/heads/forge-branch only-on-forge $new
refs/heads/main forge-$old-not-ancestor-of-github-$(s12 "$n" main)" "$@"
  run "$n" --overwrite-forge "$@"
  expect_eq "$n: exit 0" 0 "$RC"
  expect_has "$n: summary" "mirrored=1 skipped_archived=0 not_on_forge=0 refused=0 failed=0" "$OUT"
  expect_lacks "$n: the forge-only branch is gone" "forge-branch" "$(on_forge "acme/$n")"
  expect_same "$n: the forge equals GitHub, rewritten main included" "$(on_github "$n")" "$(on_forge "acme/$n")"
}
overwrite_case overwrite
overwrite_case overwrite-only-existing --only-existing

# 14. a mixed-case GitHub name reaches a lowercase forge repository through a mixed-case owner
mkorigin MixedCase; forge_create mixedcase
set_list MixedCase
run mixed-case --only-existing --forge-owner AcMe
expect_eq "mixed case: exit 0" 0 "$RC"
expect_has "mixed case: summary" "mirrored=1 skipped_archived=0 not_on_forge=0 refused=0 failed=0" "$OUT"
expect_same "mixed case: the lowercase repository has GitHub's refs" "$(on_github MixedCase)" "$(on_forge acme/mixedcase)"
expect_eq "mixed case: the forge keeps its own spelling" acme/mixedcase "$(api "$FORGE/api/v1/repos/AcMe/MixedCase" | jq -r .full_name)"

# ---- other paths -----------------------------------------------------------------------
# 15. --lfs, with a stand-in that records its arguments. Real git-lfs is not exercised here.
mkdir -p "$T/lfs"
cat >"$T/lfs/git-lfs" <<SH
#!/bin/sh
printf 'git-lfs-standin %s in %s\n' "\$*" "\${PWD##*/}" >>"$T/shim/argv.log"
[ ! -e "$T/lfs/fail-\$1" ]
SH
chmod +x "$T/lfs/git-lfs"
line_of() { grep -nF -- "$1" <<<"$SEG" | head -n1 | cut -d: -f1 || true; }
synced lfs; set_list lfs
PATH="$T/lfs:$PATH" seg_run lfs-off
expect_eq "without --lfs: exit 0" 0 "$RC"
expect_lacks "without --lfs: git-lfs is not called" "git-lfs-standin" "$SEG"
commit lfs three; to_github lfs main
PATH="$T/lfs:$PATH" seg_run lfs-on --lfs
expect_eq "--lfs: exit 0" 0 "$RC"
expect_has "--lfs: every object is fetched, in the mirror" "git-lfs-standin fetch --all in lfs.git" "$SEG"
expect_has "--lfs: every object is pushed to the forge's URL" "git-lfs-standin push --all $FORGE/acme/lfs.git in lfs.git" "$SEG"
F=$(line_of "git-lfs-standin fetch --all") P=$(line_of "push --mirror") L=$(line_of "git-lfs-standin push --all")
expect_eq "--lfs: order is lfs fetch, push --mirror, lfs push" yes \
  "$(if [ "${F:-0}" -gt 0 ] && [ "${P:-0}" -gt "${F:-0}" ] && [ "${L:-0}" -gt "${P:-0}" ]; then echo yes; else echo "no: $F $P $L"; fi)"
commit lfs four; to_github lfs main
BEFORE=$(raw_refs acme/lfs); : >"$T/lfs/fail-fetch"
PATH="$T/lfs:$PATH" seg_run lfs-fetch-fails --lfs
rm -f "$T/lfs/fail-fetch"
expect_eq "--lfs, fetch fails: exit 1" 1 "$RC"
expect_has "--lfs, fetch fails: counted as failed" "mirrored=0 skipped_archived=0 not_on_forge=0 refused=0 failed=1" "$OUT"
expect_lacks "--lfs, fetch fails: nothing was pushed" "push" "$SEG"
expect_same "--lfs, fetch fails: forge refs unchanged" "$BEFORE" "$(raw_refs acme/lfs)"
: >"$T/lfs/fail-push"
PATH="$T/lfs:$PATH" seg_run lfs-push-fails --lfs
rm -f "$T/lfs/fail-push"
expect_eq "--lfs, push fails: exit 1" 1 "$RC"
expect_has "--lfs, push fails: counted as failed" "mirrored=0 skipped_archived=0 not_on_forge=0 refused=0 failed=1" "$OUT"

# 16. a forge owner that is a user: POST /user/repos creates under the token's own user
mkorigin owned; set_list owned
seg_run user-owner --owner-type user --forge-owner "$ADMIN"
expect_eq "user owner: exit 0" 0 "$RC"
expect_has "user owner: created through /user/repos" "$FORGE/api/v1/user/repos" "$SEG"
expect_lacks "user owner: no organisation is looked up or created" "/api/v1/orgs" "$SEG"
expect_eq "user owner: the repository is private, as on GitHub" "$ADMIN/owned true" \
  "$(api "$FORGE/api/v1/repos/$ADMIN/owned" | jq -r '"\(.full_name) \(.private)"')"
expect_same "user owner: refs equal GitHub's" "$(on_github owned)" "$(on_forge "$ADMIN/owned")"

# 17. paging: N names in pages of 100 are all listed, once each
page_case() { # page_case N PAGES: PAGES = requests expected, the last of them for the empty page
  local n=$1 pages=$2 want p
  want=$(seq -f 'p%03g' 1 "$n")
  for p in $(seq 1 $(((n + 99) / 100))); do
    sed -n "$((p * 100 - 99)),$((p * 100))p" <<<"$want" \
      | jq -Rnc '[inputs | {name: ., archived: false, private: true, description: "d"}]' >"$T/stub/repos-$p.json"
  done
  mv "$T/stub/repos-1.json" "$T/stub/repos.json"
  seg_run "pages-$n" --dry-run
  rm -f "$T"/stub/repos-*.json
  expect_eq "$n repositories: exit 0" 0 "$RC"
  expect_has "$n repositories: summary" "summary: listed=$n mirrored=0" "$OUT"
  expect_eq "$n repositories: each name once, in order" "$want" "$(sed -n 's/^.*would mirror acme\/\([^ ]*\) -> .*$/\1/p' <<<"$OUT")"
  expect_eq "$n repositories: pages requested" "$(seq 1 "$pages")" "$(sed -n 's/^.*[?&]page=\([0-9]*\).*$/\1/p' <<<"$SEG")"
}
page_case 100 2
page_case 101 3
page_case 250 4

# 18. archived repositories are skipped unless asked for
mkorigin arch; mkorigin live; set_list arch live
jq -c '.[0].archived = true' "$T/stub/repos.json" >"$T/list"; mv "$T/list" "$T/stub/repos.json"
run archived-default
expect_eq "archived, default: exit 0" 0 "$RC"
expect_has "archived, default: summary" "listed=2 mirrored=1 skipped_archived=1 not_on_forge=0 refused=0 failed=0" "$OUT"
expect_eq "archived, default: not created on the forge" 404 "$(repo_http arch)"
run archived-included --include-archived
expect_eq "--include-archived: exit 0" 0 "$RC"
expect_has "--include-archived: summary" "listed=2 mirrored=2 skipped_archived=0 not_on_forge=0 refused=0 failed=0" "$OUT"
expect_same "--include-archived: refs equal GitHub's" "$(on_github arch)" "$(on_forge acme/arch)"

# 19. the argv record of sections 8 to 18 holds no credential either
ARGV3=$(argv_since "$MARK8")
expect_lacks "sections 8-18: GitHub token is on no argument list" "$GH_TOKEN_OK" "$ARGV3"
expect_lacks "sections 8-18: forge token is on no argument list" "$GOOD_FORGE_TOKEN" "$ARGV3"
expect_lacks "sections 8-18: GitHub base64 credential is on no argument list" "$B64_GH" "$ARGV3"
expect_lacks "sections 8-18: forge base64 credential is on no argument list" "$B64_FG" "$ARGV3"

# 20. one-word value options: --name=value gives the same exit code, output and forge state
#     as --name value. Each pair runs from the same clean state (forge repo and work dir gone).
argrun() { # argrun ARGS...: run the script with exactly these arguments; sets OUT, RC
  # normalised, and without the forge's "remote:" hints, which Forgejo does not print every time
  RC=0; OUT=$(cd "$T" && PATH="$T/shim:$PATH" "${TMO[@]}" bash "$SUT" "$@" 2>&1) || RC=$?
  OUT=$(norm <<<"$OUT" | grep -v '^remote:' || true)
}
ow_reset() { # ow_reset OWNER: no repository ow on the forge under OWNER, and no local mirror of it
  api -X DELETE "$FORGE/api/v1/repos/$1/ow" >/dev/null
  rm -rf "$T/work-ow" "$T/work=ow" "$T/.work"
  expect_eq "one-word reset: $1/ow is absent" 404 "$(api_code "/repos/$1/ow")"
}
pair_case() { # pair_case LABEL OWNER WANT_RC: runs A2 (two-word) and then A1 (one-word)
  local label=$1 owner=$2 want=$3 rc2 out2 refs2
  ow_reset "$owner"; argrun "${A2[@]}"; rc2=$RC out2=$OUT refs2=$(on_forge "$owner/ow")
  expect_eq "$label, two-word form: exit $want" "$want" "$rc2"
  if [ "$want" = 0 ]; then expect_same "$label, two-word form: refs equal GitHub's" "$(on_github ow)" "$refs2"; fi
  ow_reset "$owner"; argrun "${A1[@]}"
  expect_eq "$label: one-word exit code equals two-word" "$rc2" "$RC"
  expect_eq "$label: one-word output equals two-word" "$out2" "$OUT"
  expect_eq "$label: one-word forge state equals two-word" "$refs2" "$(on_forge "$owner/ow")"
}
mkorigin ow; set_list ow
W="$T/work-ow"
OPTS=(--github --forge-url --forge-owner --owner-type --workdir)
VALS=(acme "$FORGE/" acme org "$W")
A2=() A1=()
for i in "${!OPTS[@]}"; do A2+=("${OPTS[$i]}" "${VALS[$i]}"); A1+=("${OPTS[$i]}=${VALS[$i]}"); done
pair_case "one-word, every value option" acme 0
for i in "${!OPTS[@]}"; do  # one option in one word, the rest in two
  A1=()
  for j in "${!OPTS[@]}"; do
    if [ "$i" = "$j" ]; then A1+=("${OPTS[$j]}=${VALS[$j]}"); else A1+=("${OPTS[$j]}" "${VALS[$j]}"); fi
  done
  pair_case "one-word ${OPTS[$i]}" acme 0
done
A2=(--github acme --forge-url "$FORGE" --forge-owner "$ADMIN" --owner-type user --workdir "$W")
A1=(--github=acme --forge-url="$FORGE" --forge-owner="$ADMIN" --owner-type=user --workdir="$W")
pair_case "one-word --owner-type=user" "$ADMIN" 0
A2=(--github acme --forge-url "$FORGE" --workdir "$T/work=ow")
A1=(--github=acme --forge-url="$FORGE" --workdir="$T/work=ow")
pair_case "one-word value holding '='" acme 0
expect_eq "one-word value holding '=': the mirror is in that directory" yes "$([ -d "$T/work=ow/ow.git" ] && echo yes || echo no)"
# an empty value in one word fails, or falls back to the default, exactly as an empty second word
for i in "${!OPTS[@]}"; do
  A2=() A1=()
  for j in "${!OPTS[@]}"; do
    if [ "$i" = "$j" ]; then A2+=("${OPTS[$j]}" ""); A1+=("${OPTS[$j]}="); else A2+=("${OPTS[$j]}" "${VALS[$j]}"); A1+=("${OPTS[$j]}" "${VALS[$j]}"); fi
  done
  case ${OPTS[$i]} in --forge-owner|--workdir) want=0 ;; *) want=1 ;; esac
  pair_case "empty ${OPTS[$i]}=" acme "$want"
done
ow_reset acme; argrun --github= --forge-url "$FORGE" --workdir "$W"
expect_has "empty --github=: the required-option message" "--github and --forge-url are required" "$OUT"
argrun --github acme --forge-url "$FORGE" --workdir "$W" --owner-type=
expect_has "empty --owner-type=: the org-or-user message" "--owner-type must be org or user" "$OUT"
# the word after a two-word value option is its value, even when it looks like --name=value
argrun --github acme --forge-url "$FORGE" --workdir "$W" --dry-run --forge-owner --owner-type=user
expect_eq "value word --owner-type=user after --forge-owner: exit 0" 0 "$RC"
expect_has "value word --owner-type=user after --forge-owner: it is the forge owner" "would mirror acme/ow -> --owner-type=user/ow" "$OUT"
# flag options take no value, and an unknown option in one word is still unknown
for f in --user --include-archived --lfs --dry-run --only-existing --overwrite-forge --foo; do
  v=1; [ "$f" = --foo ] && v=bar
  mark=$(wc -l <"$T/shim/argv.log")
  argrun --github acme --forge-url "$FORGE" --workdir "$W" "$f=$v"
  expect_eq "$f=$v: exit 1" 1 "$RC"
  expect_has "$f=$v: rejected as an unknown argument" "unknown argument: $f=$v" "$OUT"
  expect_eq "$f=$v: no curl or git was started" "" "$(argv_since "$mark")"
done
ow_reset acme; ow_reset "$ADMIN"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
