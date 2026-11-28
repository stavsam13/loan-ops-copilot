#!/usr/bin/env bash
# Claude Code PreToolUse hook (matcher: Bash). Enforces the git and PR rules in CLAUDE.md:
#   - never push to main (explicit refspec, HEAD:main, --all/--mirror, or a bare push while on main)
#   - never force-push (--force, -f, +refspec); --force-with-lease is allowed except to main
#   - gh pr create: base must be main, must run from a non-main branch with a clean tree, and the
#     test command of every touched area with code must pass. Missing tooling blocks the PR.
# Exit 0 allows the command; exit 2 blocks it and the stderr message is shown to Claude.
# It only reads the command text to decide; it never executes any part of it.
# This is a guardrail for AI sessions, not a security boundary: branch protection is.
set -o pipefail # no -u: macOS bash 3.2 treats empty arrays as unbound
set -f # never glob-expand words split from the command text

input=$(cat)

# Fast path: most Bash calls have nothing to do with pushing or PRs.
[[ $input == *push* || $input == *pr*create* ]] || exit 0

block() {
    echo "pre-pr-gate: BLOCKED: $*" >&2
    exit 2
}

command -v jq >/dev/null 2>&1 || block "jq is required by .claude/hooks/pre-pr-gate.sh to check git push / gh pr create. Install jq."

cmd=$(jq -r '.tool_input.command // empty' <<<"$input")
[[ -n $cmd ]] || exit 0
cwd=$(jq -r '.cwd // empty' <<<"$input")
cd "${cwd:-${CLAUDE_PROJECT_DIR:-.}}" 2>/dev/null || exit 0
git rev-parse --git-dir >/dev/null 2>&1 || exit 0

current_branch=$(git symbolic-ref --short -q HEAD || true)

strip_ref() { # strip quotes and refs/heads/ from a ref name
    local r=${1//\"/}
    r=${r//\'/}
    echo "${r#refs/heads/}"
}

check_push() { # args: words after "push"
    local positional=() w skip_next=0 lease=0
    for w in "$@"; do
        if ((skip_next)); then skip_next=0; continue; fi
        w=${w//\"/}
        w=${w//\'/}
        case $w in
            --force | --force-if-includes) block "force-push is not allowed (CLAUDE.md rule 5). Use --force-with-lease on your own branch if you really must." ;;
            --force-with-lease*) lease=1 ;;
            --all | --mirror) block "'git push $w' would push main. Push your branch by name instead." ;;
            -o | --push-option | --repo | --receive-pack | --exec) skip_next=1 ;;
            --*) ;;
            -*f*) block "force-push is not allowed (CLAUDE.md rule 5): '$w'." ;;
            -*) ;;
            *) positional+=("$w") ;;
        esac
    done

    local refspecs=("${positional[@]:1}") dest r
    if ((${#refspecs[@]} == 0)); then
        [[ $current_branch == main ]] && block "you are on main; 'git push' would push to main (CLAUDE.md rule 1). Create a branch first."
        return 0
    fi
    for r in "${refspecs[@]}"; do
        [[ $r == +* ]] && block "force-push via '+refspec' is not allowed (CLAUDE.md rule 5): '$r'."
        if [[ $r == *:* ]]; then dest=${r##*:}; else dest=$r; fi
        [[ $dest == HEAD ]] && dest=$current_branch
        dest=$(strip_ref "$dest")
        [[ $dest == main ]] && block "pushing to main is not allowed (CLAUDE.md rule 1): 'git push ... $r'. Push a branch and open a PR."
    done
    return 0
}

run_area_tests() { # args: dir, build file, tool, test command words...
    local dir=$1 build_file=$2 tool=$3
    shift 3
    [[ -f $dir/$build_file ]] || return 0 # directory touched but no code yet
    command -v "$tool" >/dev/null 2>&1 || block "$dir was changed but '$tool' is not on PATH, so its tests can't run. Install it, run '$*' in $dir, then retry."

    if [[ $dir == services/loan-service ]]; then
        command -v java >/dev/null 2>&1 || block "$dir needs Java 25 but 'java' is not on PATH."
        local version_line major
        version_line=$(java -version 2>&1 | head -n 1)
        [[ $version_line =~ \"([0-9]+) ]] && major=${BASH_REMATCH[1]} || major=0
        ((major >= 25)) || block "$dir needs Java 25, found: $version_line"
    fi

    local log
    log=$(mktemp)
    echo "pre-pr-gate: running '$*' in $dir ..." >&2
    if ! (cd "$dir" && CI=true "$@") >"$log" 2>&1; then
        echo "--- last 40 lines of '$*' in $dir ---" >&2
        tail -n 40 "$log" >&2
        rm -f "$log"
        block "tests failed in $dir ('$*'). Fix them before opening the PR (CLAUDE.md testing rules)."
    fi
    rm -f "$log"
}

check_pr_create() { # args: words after "gh pr create"
    local w prev="" base="" head=""
    for w in "$@"; do
        w=${w//\"/}
        w=${w//\'/}
        case $prev in --base | -B) base=$w ;; --head | -H) head=$w ;; esac
        case $w in --base=*) base=${w#--base=} ;; --head=*) head=${w#--head=} ;; esac
        prev=$w
    done
    [[ -z $base || $base == main ]] || block "PR base must be main (CLAUDE.md rule 3), got '$base'."
    [[ -n $current_branch ]] || block "not on a branch (detached HEAD). Switch to your slice branch first."
    [[ $current_branch != main ]] || block "you are on main. Open PRs from a slice/fix/chore branch (CLAUDE.md rule 2)."
    [[ -z $head || $head == "$current_branch" ]] || block "--head '$head' is not the checked-out branch '$current_branch'. Check it out so its tests can be run."
    [[ -z $(git status --porcelain --untracked-files=no) ]] || block "uncommitted changes to tracked files. Commit or stash them: the PR wouldn't contain what the tests ran on."

    local base_ref
    if git rev-parse -q --verify origin/main >/dev/null; then
        base_ref=origin/main
    elif git rev-parse -q --verify main >/dev/null; then
        base_ref=main
    else
        block "can't find origin/main to work out which areas the PR touches. Run 'git fetch origin'."
    fi

    local files
    files=$(git diff --name-only "$base_ref"...HEAD)
    [[ -n $files ]] || return 0

    # Areas and test commands from CLAUDE.md (Commands table).
    grep -q '^services/loan-service/' <<<"$files" && run_area_tests services/loan-service pom.xml mvn mvn -B verify
    grep -q '^agent/' <<<"$files" && run_area_tests agent pyproject.toml uv uv run pytest
    grep -q '^ui/' <<<"$files" && run_area_tests ui package.json npm npm test
    grep -q '^evals/' <<<"$files" && run_area_tests evals pyproject.toml uv uv run pytest
    return 0
}

# Split the command into simple commands on && || ; | and newlines, then inspect each one.
normalised=${cmd//&&/$'\n'}
normalised=${normalised//||/$'\n'}
normalised=${normalised//;/$'\n'}
normalised=${normalised//|/$'\n'}

while IFS= read -r segment; do
    read -r -a words <<<"$segment" || true
    n=${#words[@]}
    for ((i = 0; i < n; i++)); do
        if [[ ${words[i]} == git ]]; then
            # The subcommand is the first non-option word; -C/-c/--git-dir/--work-tree take a value.
            for ((j = i + 1; j < n; j++)); do
                case ${words[j]} in
                    -C | -c | --git-dir | --work-tree | --namespace) j=$((j + 1)) ;;
                    -*) ;;
                    push) check_push "${words[@]:j+1}"; break ;;
                    *) break ;;
                esac
            done
            break
        fi
        if [[ ${words[i]} == gh && ${words[i+1]:-} == pr && ${words[i+2]:-} == create ]]; then
            check_pr_create "${words[@]:i+3}"
            break
        fi
    done
done <<<"$normalised"

exit 0
