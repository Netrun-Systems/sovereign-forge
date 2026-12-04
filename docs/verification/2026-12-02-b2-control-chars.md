# Verdict: B2, control characters in credentials (branch `makeitso/2026-12-01-token-control-chars` @ `8e5cd64`)

**Verdict: PASS.** 0 BLOCKING findings, 4 NOTES.

Independent re-verification, 2026-12-02. The verifier was given the diff `16956af..8e5cd64`
(3 commits `ac07f09`, `28279b5`, `8e5cd64`; 7 files, +167/-2), plan item D8 and the plan's
"What not to change" list. It did not rely on the implementer's README rows: every number below
was measured in this run.

## How it was run

- A new detached worktree at `origin/makeitso/2026-12-01-token-control-chars` (`8e5cd64`), and
  `git archive` of `8e5cd64` and of main `16956af`, extracted onto WSL Ubuntu's native filesystem
  and run as root. Docker 29.1.3, Forgejo image `codeberg.org/forgejo/forgejo:15.0.12` (pinned in
  the compose file), curl 8.18.0, git 2.53.0, python 3.14.4.
- "Mixed" tree: the `16956af` tree with the branch's `tests/` directory dropped in, so the new
  assertions run against the old scripts and the old `lib.sh`.
- A separate probe script written by the verifier (not taken from the branch) for the unit,
  injection, half-deploy and contract checks below. Nothing reached github.com, a real forge or any
  host other than 127.0.0.1. No real token was used.

## Measured results

| Check | Result |
|---|---|
| `tests/mirror-from-github.test.sh` on `8e5cd64` | **198 passed, 0 failed**, rc 0 |
| `tests/verify-heads.test.sh` on `8e5cd64` | **216 passed, 0 failed**, rc 0 |
| Baseline, same suites on main `16956af` | 116 passed, 0 failed; 94 passed, 0 failed (both rc 0) |
| Branch tests against `16956af` scripts + `lib.sh` | mirror **160 passed, 38 failed**; heads **163 passed, 53 failed** (rc 1 each). Every failure is a new D8 assertion; no earlier assertion failed |
| Bare `url = http://...` injection on old code (suite) | `github-inject-bare` and `forge-inject-bare`: listener counted **1 hit** each, in both suites |
| Same on new code (suite) | listener **0 hits** in all 13 cases per suite |
| Bare injection, verifier probe, old code | `GITHUB_TOKEN` injection: **1 hit** for both scripts. `FORGE_TOKEN` injection: 0 hits, because the probe pointed the GitHub API at a closed port and the run ended before the forge call |
| Bare injection, verifier probe, new code | both scripts, both tokens: rc 1, **0 hits**, the message names the variable, no token text or injected URL in stdout/stderr |
| Odd tokens (quote, backslash, space, leading dash) | mirror suite: all 8 "odd tokens" assertions PASS (they still authenticate and stay off argv). Probe: both new scripts accept `a"b\c d` / `-y\z` and proceed to the network step |
| `require_single_line` unit (probe) | under `LC_ALL=C` and `LC_ALL=C.UTF-8`: all 32 control bytes (0x01-0x1F, 0x7F) rejected with the variable named; all 95 printable ASCII bytes accepted; `café` accepted; value never in the message; unset variable under `set -u` is not an error; the second of two names is checked and named |
| Half-deploy guard, with the **real** `16956af` `lib.sh` (probe) | both scripts: rc 1, "lib.sh is older than this script"; heads status file holds `summary: failed reason=aborted at=...` |
| Half-deploy guard, suite (awk-cut `lib.sh`) | PASS in both suites on `8e5cd64`; FAIL on `16956af` as expected |
| Heads status file on refusal (probe) | `failed reason=aborted`, the prior success line is replaced, mode 0644 |
| Probe totals | **51 passed, 0 failed** |
| Token text in branch suite logs | `CTLTOKEN` occurs 0 times in either log on `8e5cd64` |

## Contract ("What not to change")

| Item | Result |
|---|---|
| Exit codes 0/1/3/4 | No existing line of either script removed or changed (`diff` old→new: 0 `<` lines). The new refusals exit 1 through `die` |
| `summary:` text and order, `failed reason=` words | Lines matching `summary:`, `reason=` or `exit N` are byte-identical old vs new in both scripts |
| `lib.sh` `log`, `die`, `need`, `load_env`, `env_get` | Lines 1-37 (the whole old file) byte-identical; one new function appended |
| File modes | `git ls-tree -r` of `16956af` and `8e5cd64`: modes identical for every path (`lib.sh` 100644, scripts and tests 100755) |
| Defaults, timeouts, refusal logic, `--status-file PATH` | Untouched: the only script change is 3 added lines after the `:?` checks in each script |

## Lint and tripwire

| Check | Result |
|---|---|
| shellcheck 0.11.0 (`koalaman/shellcheck:v0.11.0`), `-x` over `scripts/*.sh`, `cloud-init/bootstrap.sh`, `tests/*.sh` (14 files) | **rc 0**, no findings (same on `16956af`) |
| `bash -n` over the same files | rc 0 |
| `scripts/check-no-secrets.sh` | **PASS** (50 files) in the git worktree and in the archive tree |

## Findings

BLOCKING: none.

1. NOTE. `[[:cntrl:]]` follows the locale for non-ASCII: U+0085 (a C1 control) is accepted
   under `LC_ALL=C` and rejected under `LC_ALL=C.UTF-8`. Every ASCII control byte is rejected in
   both. A C1 character is not a line break for curl's config parser, so this does not reopen D8;
   it only means the README's "non-ASCII token was not tried" can now say what happens.
2. NOTE. The guard's message reads "redeploy lib.sh and both scripts together", where the plan
   suggested "redeploy all three". Same meaning; recorded only because operators grep for it.
3. NOTE. On the old code the injected config line also changed what the old `verify-heads.sh`
   printed: the forge's error body (which echoes the presented token) ended up in the
   `returned HTTP ...` log line. This is a consequence of the injection D8 removes, not a separate
   leak; no token text appears in any output on `8e5cd64`.
4. NOTE. As the branch's README already says, the deployed copy (main `16956af`) gets the check
   only when `lib.sh` and both scripts are redeployed together. The half-deploy guard was measured
   to fail loudly against the real old `lib.sh`, so a partial redeploy cannot silently skip it.

Not checked: nothing was run against github.com or a real forge; no timeout or outage was
simulated beyond a closed port.
