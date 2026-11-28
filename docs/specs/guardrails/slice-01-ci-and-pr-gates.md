# Slice 01: CI and pull-request gates

- **Feature:** guardrails (small tooling change; inception and breakdown compressed into this spec, as `CLAUDE.md` allows)
- **Branch:** `chore/ci-and-pr-gates`
- **PR:** https://github.com/stavsam13/loan-ops-copilot/pull/3
- **Status:** in review

## Goal

The repo rules in `CLAUDE.md` and `docs/workflow.md` (tests pass before a PR, never push to `main`, PRs target `main`) are enforced by tooling, not only written down: CI runs on every PR, and AI sessions in Claude Code are blocked from pushing to `main` or opening a PR with failing or unrunnable tests.

## Acceptance criteria

- [x] **AC1:** Given a PR that touches `services/loan-service/**` (or the CI workflow), when CI runs, then it runs `mvn -B verify` on Java 25 for the loan-service, and the aggregate `ci-ok` job fails if it fails.  
  Test: `.github/workflows/ci.yml` (proven by the CI run on this PR; see Implementation notes)
- [ ] **AC2:** Given a PR that touches no area with code (for example docs only), when CI runs, then area jobs are skipped and `ci-ok` passes, so `ci-ok` can be a required check without blocking docs PRs.  
  Test: `ci.yml` `changes` job + `ci-ok` job; this PR's own run
- [x] **AC3:** Given a Claude Code session, when it runs `git push` to `main` (explicit refspec, `HEAD:main`, or a bare push while on `main`), then the hook blocks it.  
  Test: `.claude/hooks/test-pre-pr-gate.sh` cases `push-*-main-*`
- [x] **AC4:** Given a Claude Code session, when it runs `git push --force` / `-f` / a `+refspec`, then the hook blocks it; `--force-with-lease` to a non-`main` branch is allowed.  
  Test: `test-pre-pr-gate.sh` cases `force-*`
- [x] **AC5:** Given `gh pr create` with a base other than `main`, or run while on `main`, then the hook blocks it.  
  Test: `test-pre-pr-gate.sh` cases `pr-base-*`, `pr-on-main`
- [x] **AC6:** Given `gh pr create` on a branch whose diff against `origin/main` touches an area with code, when that area's test command (from `CLAUDE.md`) fails, then the hook blocks the PR and shows the failure; when it passes, the PR is allowed.  
  Test: `test-pre-pr-gate.sh` cases `pr-tests-pass`, `pr-tests-fail`
- [x] **AC7:** Given a touched area whose tooling is missing (build tool not on `PATH`, or Java older than 25 for the loan-service), then the hook blocks the PR and names what is missing.  
  Test: `test-pre-pr-gate.sh` cases `pr-missing-tool`, `pr-old-java`
- [x] **AC8:** Given a docs-only diff, or a touched directory with no build file yet, then `gh pr create` is allowed without running tests.  
  Test: `test-pre-pr-gate.sh` cases `pr-docs-only`, `pr-area-without-code`
- [x] **AC9:** Given uncommitted changes to tracked files, then `gh pr create` is blocked (the tests would run on code that isn't in the PR).  
  Test: `test-pre-pr-gate.sh` case `pr-dirty-tree`
- [x] **AC10:** CI also runs the hook's test script, so the hook can't silently break.  
  Test: `ci.yml` job `hooks`

## Test plan

| Level | What | Data |
| --- | --- | --- |
| Unit | `test-pre-pr-gate.sh`: feeds hook JSON to the script in a throwaway git repo with a local bare `origin`, and fakes `mvn` / `java` on `PATH` | Temp repos created per case |
| Integration | CI run on this PR: `changes`, `hooks`, `loan-service` and `ci-ok` jobs | This branch |

## Grilling log

| # | Question | Answer |
| --- | --- | --- |
| 1 | The loan-service has never compiled and has no tests, so `mvn verify` in CI may be red from day one. Run it for real, compile only, or make it non-blocking? | **Run it for real and accept red.** If it fails, fixing the build becomes the first Phase 1 slice. `ci-ok` is made a required check only once it has been green. |
| 2 | What should the Claude Code hook enforce before `gh pr create` / `git push`? | **Guards plus touched-area tests:** always block pushes to `main` and PRs whose base isn't `main`; for `gh pr create`, run the `CLAUDE.md` test command of every touched area with code and block on failure. Docs-only diffs skip tests. |
| 3 | If a touched area's tests can't run (tool missing, Java < 25, Docker down), what should the hook do? | **Block the PR** and say what's missing. "Couldn't run the tests" counts as "tests not passing", in line with `CLAUDE.md`. |

## Decisions

- CI is one workflow (`.github/workflows/ci.yml`) that always runs on PRs to `main` and pushes to `main`. A `changes` job decides which area jobs run, and an aggregate `ci-ok` job is the single check to make required (path-filtered workflows would leave a required check pending forever on docs PRs).
- Only the loan-service gets a CI job now; agent, UI and evals jobs are added when those directories have code (the `changes` job already reports them).
- Actions are first-party only (`actions/checkout`, `actions/setup-java`) and pinned to commit SHAs. The workflow token is read-only (`contents: read`).
- Force-push: `--force`, `-f` and `+refspec` are always blocked; `--force-with-lease` is allowed except to `main`.
- The hook is a guardrail for AI sessions, not a security boundary: it inspects the command text best-effort and never executes it. Branch protection on GitHub is the real enforcement for everyone, and the owner turns it on (it changes a shared setting).

## Deferred

| Item | Reason | Target slice |
| --- | --- | --- |
| CI jobs for agent, UI and evals | No code in those directories yet | First slice that adds code there |
| Branch protection on `main` | Repo setting; owner applies it with the command in the PR | Owner, after this PR merges |
| Making `ci-ok` required | Wait until loan-service CI has been green once (grilling #1) | First Phase 1 slice |

## Implementation notes

- Hook tests written first: 24 blocking cases failed against an empty hook, and all 34 cases pass after implementation, on macOS bash 3.2 and with `init.defaultBranch=master`.
- `push` only counts as the git subcommand when it is the first non-option word after `git` (handles `git -C dir push`), so `git commit -m "fix push to main"` is not blocked. No `set -u`, because macOS bash 3.2 treats empty arrays as unbound.
- AC1 and AC10 are proven by the CI run on this PR. This machine has no `mvn`, Java 21 and no running Docker, so loan-service `mvn verify` could not run locally; this PR doesn't touch `services/loan-service`, so the hook didn't need to run it.
- CI run on PR #3 (run 46160664949): all jobs green. `loan-service` compiled 14 sources on Java 25 and built the jar, but reported "No tests to run", so the draft compiles and no build-fix slice is needed; Phase 1 starts on tests. `hooks`: 34/34 on Ubuntu.
- AC2 (docs-only PR skips area jobs, `ci-ok` passes) is not proven yet: this PR touches `ci.yml`, so every job ran. The first docs-only PR after merge (for example #2 once updated with `main`) proves it.
