# TODO

Open work on the kit, as of 2026-11-29. Work that is finished and verified is recorded in the README's [Verification status](README.md#verification-status), not here. Nothing in this file is a secret, and it names no host, repository or person.

## Verify on the next real run

The first nightly run of `verify-heads.sh` and of the real mirror with the token header on stdin (main `cfa0c3a`) happened on 2026-11-29 and passed; it is recorded under [Checked, 2026-11-29](README.md#checked-2026-11-29). What that run did not show:

- [ ] The process list of a live mirror run. The 2026-11-29 run was checked only afterwards, from its journal, logs and status files (no token material in any of them). Sample the process table while a real run is in flight, and record how many `curl` command lines were seen and that none held a token or an `Authorization` header.

## Known defects

- [ ] `mirror-from-github.sh`: a later GitHub page that answers HTTP 200 with an empty body ends the listing silently, and the run still exits 0 having mirrored only the repositories listed so far. `verify-heads.sh` treats such a page as a listing error (exit 1); the mirror script should do the same, with a test.
- [ ] `mirror-from-github.sh`: with an unreachable forge and no `--only-existing`, the run exits with curl's own code (6, 7 or 52) instead of the documented 1.
- [ ] `mirror-from-github.sh --help` prints six lines of code after the header comment.
- [ ] `verify-heads.sh`: `--status-file=PATH` (one word) is rejected as an unknown argument and an existing status file is not replaced. Only `--status-file PATH` is recognised.
- [ ] `verify-heads.sh`: a status path that starts with a dash cannot be written, because `mktemp` and `mv` are called without `--`.
- [ ] `verify-heads.sh`: after SIGTERM or SIGHUP sent to the process group during a git call, a `timeout` or `git` child can outlive the script until git's own limit ends it (up to 120 s).
- [ ] `verify-heads.sh`: a signal that lands in the one-command window while the finished summary is renamed into place turns a real success into a failure line. It errs on the safe side.
- [ ] Both scripts: a token that contains a line feed breaks the input given to `curl -K -`. A trailing line feed made curl refuse to run (`mirror-from-github.sh`), and a crafted second line was acted on by curl (`verify-heads.sh`). Reject such a token up front in both. Tokens come from the operator's own environment, so this is hardening.

## Tests

- [ ] The 28 assertions for the mirror safety options (README, 2026-11-25) were run from a harness that is not in this repository. Rebuild it under `tests/`, or keep the README row as a dated record. `tests/mirror-from-github.test.sh` repeats one refusal case, not the others.
- [ ] `tests/mirror-from-github.test.sh` does not cover `--lfs`, a user-owned forge, GitHub pagination past the first page, `--include-archived`, a refused forced update or `--overwrite-forge`. All of these were compared by hand on 2026-11-28, old version against new, and were identical, but they are not in the committed test.
- [ ] `tests/verify-heads.test.sh` has no assertion for the network timeouts, for the escaping in `curl_h`, or for the Docker volume clean-up: with each of those removed the test still gives 89 passed.
- [ ] Real `git-lfs` has never been exercised with `--lfs`, only a stand-in that records its arguments.
- [ ] When the script under test is replaced by `exit 0`, 6 of the 40 mirror assertions and 17 of the 89 heads assertions still pass. Each suite as a whole fails, but those assertions prove nothing on their own.
- [ ] `.forgejo/workflows/ci.yml` and `make lint` do not run or lint anything under `tests/`. Add a `make test` target and decide whether CI runs it (it needs Docker).

## Kit gaps

- [ ] The nightly wrapper, systemd unit and timer we use to run the mirror and then the heads check are not in the kit. Ship an example.
- [ ] Nothing reads the mirror's or the heads check's status file: the kit has no alerting (see "What this does not do" in the README). A reader must apply the freshness rule in the `verify-heads.sh` header: the line starts with `summary: listed=` and its `at=` time is recent.
- [ ] Neither script has run against github.com for an organisation of more than one page of repositories (more than 100).
- [ ] The Azure path is unverified and unmaintained (see the README).
