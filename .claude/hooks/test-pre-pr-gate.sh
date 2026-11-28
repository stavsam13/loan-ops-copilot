#!/usr/bin/env bash
# Tests for pre-pr-gate.sh. Each case builds a throwaway repo with a local bare "origin",
# runs the hook with a fake PreToolUse payload and checks the exit code (0 = allow, 2 = block).
# Build tools (mvn, java) are fakes on a sandboxed PATH, so no real build runs.
set -uo pipefail

HOOK="$(cd "$(dirname "$0")" && pwd)/pre-pr-gate.sh"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
pass=0
fail=0

# A PATH holding only what the hook needs, so the host's real mvn/java/uv/npm can't leak in.
BASEBIN="$WORK/basebin"
mkdir -p "$BASEBIN"
for tool in bash sh git jq cat grep sed tail head mktemp rm tr env dirname; do
    ln -s "$(command -v "$tool")" "$BASEBIN/$tool"
done

# new_repo: fresh origin + clone with one commit on main, then a 'feature' branch checked out.
new_repo() {
    CASE_DIR=$(mktemp -d "$WORK/case.XXXX")
    git init -q --bare -b main "$CASE_DIR/origin.git"
    git clone -q "$CASE_DIR/origin.git" "$CASE_DIR/repo" 2>/dev/null
    REPO="$CASE_DIR/repo"
    git -C "$REPO" config user.email test@example.com
    git -C "$REPO" config user.name test
    git -C "$REPO" config commit.gpgsign false
    git -C "$REPO" symbolic-ref HEAD refs/heads/main # independent of init.defaultBranch
    echo "# test" > "$REPO/README.md"
    git -C "$REPO" add README.md
    git -C "$REPO" commit -q -m init
    git -C "$REPO" push -q origin main
    git -C "$REPO" switch -q -c feature
    BIN="$CASE_DIR/bin"
    mkdir -p "$BIN"
}

# commit_file <path>: create and commit a file on the current branch.
commit_file() {
    mkdir -p "$REPO/$(dirname "$1")"
    echo "x" > "$REPO/$1"
    git -C "$REPO" add "$1"
    git -C "$REPO" commit -q -m "add $1"
}

fake_mvn() {   # fake_mvn <exit code>
    printf '#!/bin/sh\necho "fake mvn ran: $*"\necho "BUILD RESULT %s"\nexit %s\n' "$1" "$1" > "$BIN/mvn"
    chmod +x "$BIN/mvn"
}

fake_java() {  # fake_java <major version>
    printf '#!/bin/sh\necho "openjdk version \\"%s.0.1\\" 2025-10-21" >&2\n' "$1" > "$BIN/java"
    chmod +x "$BIN/java"
}

# run_case <name> <expected exit> <command> [stderr must contain]
run_case() {
    local name=$1 expected=$2 command=$3 needle=${4:-}
    local payload out code
    payload=$(jq -n --arg c "$command" --arg d "$REPO" \
        '{tool_name: "Bash", tool_input: {command: $c}, cwd: $d}')
    out=$(cd "$REPO" && printf '%s' "$payload" | PATH="$BIN:$BASEBIN" CLAUDE_PROJECT_DIR="$REPO" \
        "$BASEBIN/bash" "$HOOK" 2>&1 >/dev/null)
    code=$?
    if [[ $code -ne $expected ]]; then
        echo "FAIL $name: expected exit $expected, got $code"; echo "$out" | sed 's/^/    /'
        fail=$((fail + 1)); return
    fi
    if [[ -n $needle && $out != *"$needle"* ]]; then
        echo "FAIL $name: stderr does not contain '$needle'"; echo "$out" | sed 's/^/    /'
        fail=$((fail + 1)); return
    fi
    echo "ok   $name"
    pass=$((pass + 1))
}

# --- unrelated commands are never blocked ---
new_repo
run_case unrelated-command 0 "ls -la"
run_case unrelated-mentions-push-word 0 "echo pushed"
run_case commit-message-mentions-push-main 0 "git commit -m 'fix push to main'"
run_case git-dash-C-push-main-blocked 2 "git -C . push origin main"

# --- AC3: pushes to main are blocked ---
new_repo
run_case push-explicit-main-blocked 2 "git push origin main" "main"
run_case push-head-to-main-blocked 2 "git push origin HEAD:main"
run_case push-refs-heads-main-blocked 2 "git push origin feature:refs/heads/main"
run_case push-chained-main-blocked 2 "git add . && git push origin main"
run_case push-quoted-main-blocked 2 "git push origin 'main'"
run_case push-all-blocked 2 "git push --all origin"
run_case push-feature-allowed 0 "git push -u origin feature"
git -C "$REPO" switch -q main
run_case push-bare-on-main-blocked 2 "git push"
run_case push-remote-only-on-main-blocked 2 "git push origin"

# --- AC4: force pushes ---
new_repo
run_case force-long-blocked 2 "git push --force origin feature" "force"
run_case force-short-blocked 2 "git push -f origin feature"
run_case force-combined-short-blocked 2 "git push -uf origin feature"
run_case force-plus-refspec-blocked 2 "git push origin +feature"
run_case force-with-lease-feature-allowed 0 "git push --force-with-lease origin feature"
run_case force-with-lease-main-blocked 2 "git push --force-with-lease origin main"

# --- AC5: PR base and head ---
new_repo
commit_file docs/note.md
run_case pr-base-other-blocked 2 "gh pr create --base develop --title x" "base"
run_case pr-base-equals-other-blocked 2 "gh pr create --base=develop --title x"
run_case pr-base-short-other-blocked 2 "gh pr create -B develop --title x"
run_case pr-base-main-allowed 0 "gh pr create --base main --title x --body y"
run_case pr-head-other-branch-blocked 2 "gh pr create --head other --title x"
git -C "$REPO" switch -q main
run_case pr-on-main-blocked 2 "gh pr create --title x"

# --- AC8: nothing to test ---
new_repo
commit_file docs/note.md
run_case pr-docs-only-allowed 0 "gh pr create --title x"
new_repo
commit_file agent/notes.md
run_case pr-area-without-code-allowed 0 "gh pr create --title x"

# --- AC6: touched area tests run and gate the PR ---
new_repo
commit_file services/loan-service/pom.xml
fake_java 25
fake_mvn 0
run_case pr-tests-pass-allowed 0 "gh pr create --title x"
fake_mvn 1
run_case pr-tests-fail-blocked 2 "gh pr create --title x" "BUILD RESULT 1"
run_case pr-chained-after-push-tests-fail-blocked 2 "git push -u origin feature && gh pr create --title x" "BUILD RESULT 1"

# --- AC7: missing or wrong tooling blocks ---
new_repo
commit_file services/loan-service/pom.xml
fake_java 25
run_case pr-missing-tool-blocked 2 "gh pr create --title x" "mvn"
fake_mvn 0
fake_java 21
run_case pr-old-java-blocked 2 "gh pr create --title x" "Java 25"
rm "$BIN/java"
run_case pr-no-java-blocked 2 "gh pr create --title x" "java"

# --- AC9: uncommitted tracked changes block ---
new_repo
commit_file docs/note.md
echo "changed" >> "$REPO/README.md"
run_case pr-dirty-tree-blocked 2 "gh pr create --title x" "uncommitted"

echo
echo "$pass passed, $fail failed"
[[ $fail -eq 0 ]]
