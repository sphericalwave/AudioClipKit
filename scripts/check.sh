#!/bin/bash
# Unit-test gate: swift test for this package on the Mac, at background priority.
# No simulator.
# Exit 0 = green (or NO TESTS: nothing covers the change). Anything else = red.
#
#   scripts/check.sh               # tests related to the change
#   scripts/check.sh --all         # every test (nightly)
#   scripts/check.sh FooTests      # only these test classes/suites (swift test --filter)
#
# "Related": Swift files changed against origin/main (committed, uncommitted
# or new) -> the types they declare -> test files that mention those types,
# plus changed test files. Package.swift, Package.resolved or this script
# changing runs everything.
#
# Env:
#   DEVELOPER_DIR  Xcode to use (default: xcode-select's)
set -uo pipefail

cd "$(dirname "$0")/.."

base_branch=origin/main
test_dir=Tests

# Types declared in test files: test classes and suites (and any helpers,
# which match nothing in --filter).
test_types() {
    grep -hoE '^[[:space:]]*([a-z@A-Z]+ )*(class|struct) [A-Za-z_][A-Za-z0-9_]*' "$@" |
        awk '{print $NF}' | sort -u
}

related_tests() {
    local base changed
    base=$(git merge-base HEAD "$base_branch")
    changed=$( { git diff --name-only "$base"; git ls-files --others --exclude-standard; } | sort -u)
    if echo "$changed" | grep -qE '^Package(@.*)?\.(swift|resolved)$|^scripts/check\.sh$'; then
        echo ALL
        return
    fi
    local tests=() types=()
    while read -r f; do
        [ -f "$f" ] || continue
        case "$f" in
            "$test_dir"/*.swift) tests+=("$f") ;;
            *.swift)
                while read -r t; do types+=("$t"); done < <(grep -hoE \
                    '^[[:space:]]*([a-z@A-Z]+ )*(class|struct|enum|actor|protocol|extension) [A-Za-z_][A-Za-z0-9_]*' "$f" |
                    awk '{print $NF}' | grep -vxE 'func|var|let|init|subscript|case' | sort -u) ;;
        esac
    done <<< "$changed"
    if [ ${#types[@]} -gt 0 ]; then
        local pattern
        pattern=$(printf '%s|' "${types[@]}"); pattern="${pattern%|}"
        while read -r f; do tests+=("$f"); done < <(grep -rlwE "$pattern" "$test_dir" --include='*.swift')
    fi
    [ ${#tests[@]} -gt 0 ] || return 0
    printf '%s\n' "${tests[@]}" | sort -u | tr '\n' '\0' | xargs -0 bash -c "$(declare -f test_types); test_types \"\$@\"" _
}

filter=""
if [ "${1:-}" = "--all" ]; then
    echo "check: every test"
elif [ $# -gt 0 ]; then
    filter=$(printf '%s|' "$@"); filter="${filter%|}"
else
    ids=$(related_tests)
    if [ "$ids" = "ALL" ]; then
        echo "check: package or test setup changed, every test"
    elif [ -z "$ids" ]; then
        echo "check: NO TESTS (no unit test mentions the changed types; nothing verified)"
        exit 0
    else
        echo "check: tests in $(echo "$ids" | wc -l | tr -d ' ') related types:"
        echo "$ids" | sed 's/^/  /'
        filter=$(echo "$ids" | paste -sd'|' -)
    fi
fi

log=".build/check/$(date +%Y%m%d-%H%M%S).log"
mkdir -p .build/check

taskpolicy -b swift test --scratch-path .build/check/spm \
    ${filter:+--filter "$filter"} 2>&1 | tee "$log"
status=${PIPESTATUS[0]}

if [ "$status" -eq 0 ]; then
    echo "check: GREEN ($log)"
    exit 0
fi

echo "check: RED (swift test exit $status, $log)" >&2
grep -E 'error:|failed|✘' "$log" | grep -v '^\[' | head -40 >&2
exit "$status"
