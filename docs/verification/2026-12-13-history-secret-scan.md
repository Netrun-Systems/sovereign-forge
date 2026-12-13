# Verdict: history secret scan, every ref, 2026-12-13

**Verdict: PASS.** 0 findings from gitleaks, 0 hits from the 8 patterns of
`scripts/check-no-secrets.sh`, 0 open GitHub secret-scanning alerts.

A re-run of the history scan recorded in the README (13 commits on 2026-11-28, 14 on the second
pass). Since then 19 commits have landed on `main` after 2026-11-28 12:00. Every number below was
measured in this run, 2026-12-13 between 12:24 and 12:26 (UTC-8). Values are never printed: the
record gives counts, rule IDs and paths only.

## What was scanned

- A fresh `git clone --mirror` of the GitHub repository into a scratch directory outside any
  working checkout, so the pull-request refs come along. 11 refs: 8 branches and
  `refs/pull/1/head`, `refs/pull/2/head`, `refs/pull/3/head`.
- `git rev-list --count --all` on that mirror: **44 commits** (37 ordinary, 7 merges), equal to
  `git rev-list --count main`, so every branch and pull-request head is an ancestor of `main`.
- **138 distinct blobs** reachable from any ref; **7,916 added lines** in `git log --all -p -m -U0`
  (merge diffs included); **44 commit messages** (668 lines).
- **51 distinct paths** ever committed, the same 51 tracked on `main` today. None matches the
  never-commit list of `check-no-secrets.sh` (`.env`, `backup.env`, `identity.txt`, `*.pem`,
  `*.key`, `*.tfstate`).

## Tools

- gitleaks **8.21.2** (`zricethezav/gitleaks:v8.21.2`), default rule set, `--redact`.
- The 8 regular expressions of `scripts/check-no-secrets.sh`, copied unchanged into a scratch
  script and applied with `grep -E` to history instead of the tracked tree.
- git 2.55.0.

## Results

| Scan | Scope | Result |
|---|---|---|
| `gitleaks git --redact --log-opts="--all --full-history"` | every commit with a diff of its own | 37 commits scanned, **no leaks** |
| `gitleaks git --redact --log-opts="--all --full-history -m"` | the same plus merge diffs | 44 commits scanned, **no leaks** |
| `gitleaks dir --redact` over `git log --all --format=%B` | all 44 commit messages | **no leaks** |
| 8 patterns over added lines | 7,916 lines, merge diffs included | **0 hits** for each pattern |
| 8 patterns over blobs | 138 distinct blobs (binary skipped, `grep -I`) | **0 hits** for each pattern |
| 8 patterns over commit messages | 668 lines | **0 hits** for each pattern |
| Never-commit filenames | 51 paths in history | **0 matches** |

## The scanners work (negative control)

A throwaway repository (4 commits) received a generated, never-issued AWS access key id and GitHub
token in a committed file that a later commit deleted, plus the same GitHub token in a commit
message. Both scanners fired:

| Scanner | Result on the control |
|---|---|
| gitleaks, `git` mode | 2 leaks: `aws-access-token` and `github-pat`, both in `cfg.ini` of the adding commit |
| gitleaks, `dir` mode over the messages | 1 leak: `github-pat` |
| 8 patterns | "AWS access key id": 1 added line, 1 blob. "GitHub token": 1 added line, 1 blob, 1 message |

So a clean result on the real history is not a broken scanner, and a key removed by a later commit
is still caught.

## GitHub's own scanning

Read from the GitHub API on 2026-12-13 at 12:26 (UTC-8): repository visibility public;
`secret_scanning` enabled; `secret_scanning_push_protection` enabled; open and closed
secret-scanning alerts: **0**.

## Limits

- The 8 patterns are a tripwire, not a scanner (as the script says). Two blind spots found while
  copying them: the GitHub token pattern does not match fine-grained `github_pat_` tokens, and the
  "assigned a literal" pattern matches only upper-case names with a value of 16 or more characters
  from `[A-Za-z0-9/+_-]` ending the line. gitleaks covers both; it is the scan that counts.
- Not covered: objects that exist only on the hosting side and are unreachable from any ref.
- Commits pushed after this run are not covered; re-run before relying on it.
