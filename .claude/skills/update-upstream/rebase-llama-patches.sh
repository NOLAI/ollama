#!/usr/bin/env bash
# Rebase the llama/compat/*.patch stack from one llama.cpp tag to another
# using real git 3-way merges, then export the result back as patch files.
#
#   rebase-llama-patches.sh start  <old_tag> <new_tag> <patches_ref> <workdir>
#       Shallow-fetches both llama.cpp tags into <workdir>, applies every
#       llama/compat/*.patch as it exists at <patches_ref> (a commit of THIS
#       repo, usually the pre-merge HEAD) onto <old_tag>, one commit per
#       patch, then runs `git rebase --onto <new_tag> <old_tag>`.
#       On conflict: fix files in <workdir>, `git -C <workdir> add -A`,
#       `git -C <workdir> rebase --continue`, repeat.
#
#   rebase-llama-patches.sh export <workdir> <compat_dir>
#       Writes each rebased commit's diff to <compat_dir>/<patch name>.
#       Reports patches whose commit vanished (became empty = upstreamed).
#
#   rebase-llama-patches.sh latest
#       Prints the newest llama.cpp release tag (bNNNNN).
#
#   rebase-llama-patches.sh check  <tag> <compat_dir> <workdir>
#       Fresh checkout of <tag>, applies <compat_dir>/*.patch with the same
#       cmake/apply-git-patches.cmake the build uses. Exit 0 = all apply.
#
# Patches are applied in `LC_ALL=C sort` order, which matches the CMake
# applier's list(SORT): 0001..0007 (NOLAI) come before 001 (upstream Ollama).

set -euo pipefail

LLAMA_URL=${LLAMA_URL:-https://github.com/ggml-org/llama.cpp.git}
REPO_ROOT=$(git rev-parse --show-toplevel)

die() { echo "error: $*" >&2; exit 1; }

fetch_tags() { # <workdir> <tag>...
    local wd=$1; shift
    mkdir -p "$wd"
    if [ ! -d "$wd/.git" ]; then
        git -C "$wd" init -q
        git -C "$wd" remote add origin "$LLAMA_URL"
        git -C "$wd" config user.name  "patch-rebase"
        git -C "$wd" config user.email "patch-rebase@localhost"
        git -C "$wd" config core.autocrlf false
        git -C "$wd" config core.abbrev 9
    fi
    local refspecs=()
    for t in "$@"; do refspecs+=("+refs/tags/$t:refs/tags/$t"); done
    git -C "$wd" fetch -q --depth 1 origin "${refspecs[@]}"
}

cmd_start() {
    [ $# -eq 4 ] || die "usage: start <old_tag> <new_tag> <patches_ref> <workdir>"
    local old=$1 new=$2 ref=$3 wd=$4
    [ -e "$wd" ] && [ -n "$(ls -A "$wd" 2>/dev/null)" ] && die "$wd exists and is not empty"
    git -C "$REPO_ROOT" rev-parse --verify -q "$ref^{commit}" >/dev/null || die "unknown ref $ref"

    echo ">> fetching llama.cpp $old and $new"
    fetch_tags "$wd" "$old" "$new"
    git -C "$wd" checkout -q -b nolai-patches "refs/tags/$old"

    local names
    names=$(git -C "$REPO_ROOT" ls-tree --name-only "$ref" llama/compat/ \
            | grep '\.patch$' | xargs -n1 basename | LC_ALL=C sort)
    [ -n "$names" ] || die "no patches under llama/compat at $ref"

    for n in $names; do
        git -C "$REPO_ROOT" show "$ref:llama/compat/$n" > "$wd/.git/$n"
        if ! git -C "$wd" apply --index --whitespace=nowarn "$wd/.git/$n"; then
            die "$n does not apply to $old at $ref: the old stack is inconsistent; check old_tag"
        fi
        git -C "$wd" commit -q --allow-empty -m "$n"
        echo "   applied $n on $old"
    done
    echo "$new" > "$wd/.git/nolai-new-tag"
    echo "$names" > "$wd/.git/nolai-patch-names"

    echo ">> rebasing onto $new"
    if git -C "$wd" rebase --empty=drop --onto "refs/tags/$new" "refs/tags/$old" nolai-patches; then
        echo ">> rebase finished without conflicts"
    else
        echo
        echo ">> CONFLICT while rebasing. Current patch: $(cat "$wd/.git/rebase-merge/message" 2>/dev/null | head -1)"
        git -C "$wd" status --short | grep -E '^(UU|AA|DU|UD|AU|UA|DD) ' || true
        echo "Resolve in $wd, then: git -C $wd add -A && git -C $wd rebase --continue"
        exit 2
    fi
}

cmd_export() {
    [ $# -eq 2 ] || die "usage: export <workdir> <compat_dir>"
    local wd=$1 out
    out=$(cd "$2" && pwd) || die "no such dir $2"
    [ -d "$wd/.git/rebase-merge" ] && die "rebase still in progress in $wd"
    local new; new=$(cat "$wd/.git/nolai-new-tag")
    local seen=" "
    for c in $(git -C "$wd" rev-list --reverse "refs/tags/$new..nolai-patches"); do
        local n; n=$(git -C "$wd" log -1 --format=%s "$c")
        git -C "$wd" -c diff.noprefix=false diff --no-color --no-ext-diff "$c^" "$c" > "$out/$n"
        echo "   wrote $out/$n ($(git -C "$wd" diff --shortstat "$c^" "$c"))"
        seen+="$n "
    done
    for n in $(cat "$wd/.git/nolai-patch-names"); do
        case "$seen" in *" $n "*) ;; *) echo "   DROPPED $n: empty after rebase (upstreamed, or you skipped it). Delete it from $out if that is right." ;; esac
    done
}

cmd_check() {
    [ $# -eq 3 ] || die "usage: check <tag> <compat_dir> <workdir>"
    local tag=$1 dir wd=$3
    dir=$(cd "$2" && pwd) || die "no such dir $2"
    fetch_tags "$wd" "$tag"
    git -C "$wd" checkout -q -f --detach "refs/tags/$tag"
    git -C "$wd" clean -q -fdx
    (cd "$wd" && cmake -DPATCH_DIR="$dir" -DPATCH_LABEL=llama/compat \
        -P "$REPO_ROOT/cmake/apply-git-patches.cmake")
    echo ">> all patches in $dir apply cleanly to llama.cpp $tag"
}

cmd_latest() {
    git ls-remote --tags --refs "$LLAMA_URL" 'refs/tags/b*' | sed 's#.*refs/tags/##' \
        | grep -E '^b[0-9]+$' | sort -V | tail -1
}

case "${1:-}" in
    latest) cmd_latest ;;
    start)  shift; cmd_start  "$@" ;;
    export) shift; cmd_export "$@" ;;
    check)  shift; cmd_check  "$@" ;;
    *) sed -n '2,25p' "$0"; exit 1 ;;
esac
