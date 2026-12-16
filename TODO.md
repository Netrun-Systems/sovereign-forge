# TODO

Open work on the kit, as of 2026-12-08 (the Tests section was last edited on 2026-12-16; the assertion counts quoted in it are older and were not re-measured). Work that is finished and verified is recorded in the README's [Verification status](README.md#verification-status), not here. Nothing in this file is a secret, and it names no host, repository or person.

## Verify on the next real run

The first nightly run of `verify-heads.sh` and of the real mirror with the token header on stdin (main `cfa0c3a`) happened on 2026-11-29 and passed; it is recorded under [Checked, 2026-11-29](README.md#checked-2026-11-29). What that run did not show:

- [ ] The process list of a live mirror run. The 2026-11-29 run was checked only afterwards, from its journal, logs and status files (no token material in any of them). Sample the process table while a real run is in flight, and record how many `curl` command lines were seen and that none held a token or an `Authorization` header.

## Known defects

- [ ] `verify-heads.sh`: when a git call runs into its 120 s limit, `timeout --foreground` ends `git` only. Its `git-remote-http` helper keeps running for as long as the server sends more than 1000 bytes/s, and then for up to about 60 s more, until the low-speed limit ends it. `timeout` itself returns at the limit, so the script is not held up. Measured on 2026-12-08: a helper gone 94 s past the limit in one case, and still running 210 s past it in another (README, [Checked, 2026-12-04](README.md#checked-2026-12-04-signals-during-a-run)). This came with the 2026-12-04 fix that lets a signal to the process group reach git.
- [ ] `mirror-from-github.sh`: its value options are recognised only in the two-word form (`--owner-type user`, not `--owner-type=user`); a one-word form is rejected as an unknown argument. `verify-heads.sh` accepts both since 2026-12-03.

## Tests

- [ ] `tests/verify-heads.test.sh` has no assertion for the network timeouts, for the escaping in `curl_h`, or for the Docker volume clean-up: with each of those removed the test still gives 89 passed.
- [ ] Real `git-lfs` has never been exercised with `--lfs`, only a stand-in that records its arguments.
- [ ] When the script under test is replaced by `exit 0`, 6 of the 40 mirror assertions and 17 of the 89 heads assertions still pass. Each suite as a whole fails, but those assertions prove nothing on their own.
- [ ] `.forgejo/workflows/ci.yml` does not run or lint anything under `tests/`. Decide whether CI runs `make test` (it needs Docker) and whether its lint steps cover `tests/*.sh`, as `make lint` does.

## Kit gaps

- [ ] The nightly wrapper, systemd unit and timer we use to run the mirror and then the heads check are not in the kit. Ship an example.
- [ ] Nothing reads the mirror's or the heads check's status file: the kit has no alerting (see "What this does not do" in the README). A reader must apply the freshness rule in the `verify-heads.sh` header: the line starts with `summary: listed=` and its `at=` time is recent.
- [ ] Neither script has run against github.com for an organisation of more than one page of repositories (more than 100).
- [ ] The Azure path is unverified and unmaintained (see the README).
