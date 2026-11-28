#!/usr/bin/env bash
# Test scripts/verify-heads.sh against a throwaway Forgejo (SQLite, the image pinned in
# compose/docker-compose.forgejo.yml), a stubbed GitHub API and local file origins.
# Needs docker, git, curl, jq and python3. Nothing here reaches github.com or any real forge.
#   usage: tests/verify-heads.test.sh        (exit 0 = every assertion passed)
set -Eeuo pipefail
ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
SUT="$ROOT/scripts/verify-heads.sh"
for c in docker git curl jq python3; do command -v "$c" >/dev/null || { echo "missing $c" >&2; exit 2; }; done

IMAGE=$(sed -n 's/^[[:space:]]*image:[[:space:]]*\(codeberg\.org\/forgejo\/forgejo:[^[:space:]]*\).*/\1/p' "$ROOT/compose/docker-compose.forgejo.yml" | head -n1)
[ -n "$IMAGE" ] || { echo "cannot read the Forgejo image from the compose file" >&2; exit 2; }

T=$(mktemp -d)
cd "$T"  # a worktree's .git file may hold a path git cannot follow from here
CT="verify-heads-test-$$"
STUB_PID=""
cleanup() {
  [ -z "$STUB_PID" ] || kill "$STUB_PID" 2>/dev/null || true
  docker rm -f "$CT" >/dev/null 2>&1 || true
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
expect_lacks() {
  if grep -qF -- "$2" <<<"$3"; then bad "$1 (found '$2')"; else ok "$1"; fi
}

# ---- throwaway forge -------------------------------------------------------------------
ADMIN=vhadmin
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
FORGE_TOKEN=$(docker exec -u git "$CT" forgejo admin user generate-access-token --username "$ADMIN" \
  --token-name vh --scopes all --raw)
export FORGE_TOKEN FORGE_USER=$ADMIN
api() { curl -sS -H "Authorization: token $FORGE_TOKEN" -H 'Content-Type: application/json' "$@"; }
api -X POST "$FORGE/api/v1/orgs" -d '{"username":"acme","visibility":"private"}' >/dev/null
fgit() { # authenticated git against the forge (setup only)
  local h; h="AUTHORIZATION: basic $(printf '%s' "$ADMIN:$FORGE_TOKEN" | base64 | tr -d '\n')"
  GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=http.extraheader GIT_CONFIG_VALUE_0=$h git "$@"
}

# ---- GitHub side: local file origins + stub API ----------------------------------------
GHDIR="$T/gh/acme"; mkdir -p "$GHDIR"
G="git -c user.name=t -c user.email=t@example.invalid"
mkorigin() { # mkorigin NAME: bare origin with main (2 commits) and tag v1
  local n=$1 w="$T/w-$1"
  git init -q --bare -b main "$GHDIR/$n.git"
  git init -q -b main "$w"
  $G -C "$w" commit -q --allow-empty -m one
  $G -C "$w" commit -q --allow-empty -m two
  $G -C "$w" tag v1
  git -C "$w" push -q "$GHDIR/$n.git" main v1
}
forge_create() { api -X POST "$FORGE/api/v1/orgs/acme/repos" -d "{\"name\":\"$1\",\"private\":true}" >/dev/null; }
forge_mirror() { forge_create "$1"; fgit -C "$GHDIR/$1.git" push -q --mirror "$FORGE/acme/$1.git"; }
for n in alpha beta gamma delta eps arch; do mkorigin "$n"; done
for n in alpha beta gamma delta; do forge_mirror "$n"; done   # eps and arch are never put on the forge
# beta: forge behind GitHub on main
fgit -C "$GHDIR/beta.git" push -q -f "$FORGE/acme/beta.git" "main~1:refs/heads/main"
# gamma: a branch that only the forge has
fgit -C "$GHDIR/gamma.git" push -q "$FORGE/acme/gamma.git" "main~1:refs/heads/forge-only"
# delta: a tag that points somewhere else on the forge
fgit -C "$GHDIR/delta.git" push -q -f "$FORGE/acme/delta.git" "main~1:refs/tags/v1"

GH_TOKEN_OK=stub-ok-token
cat >"$T/stub.py" <<'PY'
import http.server, os, sys, urllib.parse
D = sys.argv[1]
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        mode = open(os.path.join(D, "mode")).read().strip()
        if self.headers.get("Authorization") != "Bearer " + open(os.path.join(D, "token")).read().strip():
            self.send_response(401); self.end_headers(); self.wfile.write(b"{}"); return
        page = int(urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)["page"][0])
        if page == 1: body = open(os.path.join(D, "repos.json")).read()
        elif mode == "page2fail": self.send_response(500); self.end_headers(); return
        else: body = "[]"
        self.send_response(200); self.send_header("Content-Type", "application/json"); self.end_headers()
        self.wfile.write(body.encode())
s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
open(os.path.join(D, "port"), "w").write(str(s.server_address[1]))
s.serve_forever()
PY
mkdir -p "$T/stub"; printf '%s' "$GH_TOKEN_OK" >"$T/stub/token"; echo ok >"$T/stub/mode"
python3 "$T/stub.py" "$T/stub" & STUB_PID=$!
for _ in $(seq 1 50); do [ -s "$T/stub/port" ] && break; sleep 0.1; done
STUB_PORT=$(cat "$T/stub/port")
export GITHUB_API="http://127.0.0.1:$STUB_PORT" GITHUB_GIT_BASE="file://$T/gh" GITHUB_TOKEN=$GH_TOKEN_OK

set_list() { # set_list name[:archived] ...
  local a=() e
  for e in "$@"; do a+=("$(jq -nc --arg n "${e%%:*}" --argjson r "$([ "${e#*:}" = archived ] && echo true || echo false)" '{name:$n,archived:$r,private:true,description:""}')"); done
  printf '%s\n' "${a[@]}" | jq -sc . >"$T/stub/repos.json"
}
run() { # run ARGS... -> sets OUT (stdout), ERR (stderr), RC
  RC=0; OUT=$("$SUT" --github acme --forge-url "$FORGE" "$@" 2>"$T/err") || RC=$?; ERR=$(cat "$T/err")
  [ -z "${VH_DEBUG:-}" ] || printf '[run %s rc=%s]\n%s\n%s\n' "$*" "$RC" "$OUT" "$ERR"
}

forge_state() { # every ref the forge serves, plus a hash of every file in its repository store
  for n in alpha beta gamma delta; do fgit ls-remote "$FORGE/acme/$n.git"; done
  docker exec "$CT" sh -c 'find /data/git/repositories -type f | sort | xargs sha256sum'
  api "$FORGE/api/v1/orgs/acme/repos?limit=50" | jq -S 'map(.name)|sort'
}
BEFORE=$(forge_state)

# 1. all heads equal; the archived repository is skipped
set_list alpha arch:archived
run --status-file "$T/status"
expect_eq "equal heads: exit 0" 0 "$RC"
expect_eq "equal heads: summary" "summary: listed=2 match=1 diff=0 error=0 absent_on_forge=0 skipped_archived=1" "$OUT"
expect_eq "status file equals the printed summary" "$OUT" "$(cat "$T/status")"
expect_eq "status file leaves no temp file behind" 1 "$(find "$T" -maxdepth 1 -name 'status*' | wc -l)"

# 1b. --include-archived compares it, and it is absent on the forge
run --include-archived
expect_eq "include-archived: exit 0 (absent alone is not a diff)" 0 "$RC"
expect_has "include-archived: counted as absent" "absent_on_forge=1 skipped_archived=0" "$OUT"

# 2. forge behind GitHub on one branch
set_list alpha beta
run
expect_eq "forge behind: exit 3" 3 "$RC"
expect_has "forge behind: diff counted" "match=1 diff=1 error=0" "$OUT"
BSHA=$(git -C "$GHDIR/beta.git" rev-parse main); BOLD=$(git -C "$GHDIR/beta.git" rev-parse main~1)
expect_has "forge behind: ref and 12-char SHAs" "DIFF beta refs/heads/main github=${BSHA:0:12} forge=${BOLD:0:12}" "$OUT"
expect_lacks "forge behind: no full SHA printed" "$BSHA" "$OUT"

# 3. branch only on the forge
set_list gamma
run
expect_eq "forge-only branch: exit 3" 3 "$RC"
expect_has "forge-only branch: shown with - for GitHub" "refs/heads/forge-only github=- forge=" "$OUT"

# 4. moved tag
set_list delta
run
expect_eq "moved tag: exit 3" 3 "$RC"
expect_has "moved tag: ref named" "DIFF delta refs/tags/v1 github=" "$OUT"

# 5. repository absent on the forge
set_list alpha eps
run
expect_eq "absent repository: exit 0" 0 "$RC"
expect_has "absent repository: counted" "match=1 diff=0 error=0 absent_on_forge=1" "$OUT"
expect_has "absent repository: named" "absent on the forge: eps" "$ERR"

# 6. a forge credential the forge refuses is an error
set_list alpha
FORGE_TOKEN=wrong run
expect_eq "refused forge credential: exit 1" 1 "$RC"
expect_has "refused forge credential: error counted" "error=1" "$OUT"

# 7. bad GitHub token aborts before any comparison
GITHUB_TOKEN=wrong run
expect_eq "bad GitHub token: exit 1" 1 "$RC"
expect_lacks "bad GitHub token: no summary" "summary:" "$OUT"
expect_has "bad GitHub token: reason" "could not list the repositories" "$ERR"

# 8. an error on a later page aborts, even though page 1 listed repositories
set_list alpha; echo page2fail >"$T/stub/mode"
run
expect_eq "error on page 2: exit 1" 1 "$RC"
expect_lacks "error on page 2: no summary" "summary:" "$OUT"
echo ok >"$T/stub/mode"

# 9. a user owner and the status file with a diff
set_list beta
run --status-file "$T/status2"
expect_eq "status file written when diff: exit 3" 3 "$RC"
expect_eq "status file equals the printed summary on diff" "$(grep '^summary:' <<<"$OUT")" "$(cat "$T/status2")"

# 10. read-only: nothing on the forge changed across all of the above
AFTER=$(forge_state)
if [ "$BEFORE" = "$AFTER" ]; then ok "forge refs, repository files and repository list byte-identical after every run"
else bad "forge state changed"; diff <(echo "$BEFORE") <(echo "$AFTER") | head -n 10 || true; fi
# the script contains no write verb
if grep -nE 'git_as [a-z]+ +(push|fetch|clone|remote|update-ref)|-X +(POST|PUT|PATCH|DELETE)' "$SUT" >/dev/null; then bad "script contains a write call"; else ok "script contains no push/clone/POST/PUT/PATCH/DELETE"; fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
