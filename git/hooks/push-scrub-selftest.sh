#!/usr/bin/env bash
# Assert the pre-push half of the scrub checks what the push publishes. Run it
# by hand after editing that arm of `_chain':
#
#     git/hooks/push-scrub-selftest.sh
#
# Exits 0 when every case holds, and 1 otherwise.
#
# It pushes to a bare repo in a throwaway directory, with a temp HOME, an
# empty global and system git config, and a copy of the hooks. The commits
# that carry a hit are made with `git commit-tree', which runs no hooks, so
# the pre-commit scrub cannot stop the fixture before the push is tested. The
# hit-carrying inputs are assembled from fragments, for the reason
# scrub-selftest.sh gives.
set -euo pipefail

export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=layout-mode.sh
. "$here/layout-mode.sh"

pass=0
fail=0
root="$(mktemp -d)"
trap 'rm -rf "$root"' EXIT
mkdir -p "$root/home"

hooks="$root/hooks"
cp -r "$here" "$hooks"

realm="$root/realm"
printf '%s\n' 'origin *[:/]acme-work/*' > "$realm"
terms="$root/terms"
term="zq""xjv"
printf '%s\n' "$term" > "$terms"

key="$(printf 'QZX')-40213"    # Jira-shaped, names no real project

# new_repo DIR makes a repo with the copied hooks, a bare origin and one clean
# commit on main that the origin already has.
new_repo() {
    local dir="$1"
    git init -q --bare "$dir.git"
    git init -q -b main "$dir"
    git -C "$dir" config core.hooksPath "$hooks"
    git -C "$dir" config realm.workFile "$realm"
    git -C "$dir" config scrub.termsFile "$terms"
    git -C "$dir" config user.name "Test Person"
    git -C "$dir" config user.email "test@example.com"
    git -C "$dir" remote add origin "$dir.git"
    put "$dir" main a.txt "a"
    seed "$dir" main
    git -C "$dir" branch -q -u origin/main main
}

# put DIR BRANCH FILE TEXT commits FILE=TEXT on BRANCH through plumbing,
# without running a hook. The worktree follows only when BRANCH is checked
# out, so it stays clean as it would after a real commit.
put() {
    local dir="$1" branch="$2" file="$3" text="$4" idx parent blob tree c
    idx="$root/index.$$"
    parent="$(git -C "$dir" rev-parse -q --verify "refs/heads/$branch" || true)"
    rm -f "$idx"
    if [ -n "$parent" ]; then
        GIT_INDEX_FILE="$idx" git -C "$dir" read-tree "$parent"
    fi
    blob="$(printf '%s\n' "$text" | git -C "$dir" hash-object -w --stdin)"
    GIT_INDEX_FILE="$idx" git -C "$dir" update-index --add \
        --cacheinfo "100644,$blob,$file"
    tree="$(GIT_INDEX_FILE="$idx" git -C "$dir" write-tree)"
    c="$(git -C "$dir" commit-tree "$tree" ${parent:+-p "$parent"} -m "edit $file")"
    git -C "$dir" update-ref "refs/heads/$branch" "$c"
    rm -f "$idx"
    if [ "$(git -C "$dir" symbolic-ref HEAD)" = "refs/heads/$branch" ]; then
        git -C "$dir" reset -q --hard
    fi
}

# commit_tree DIR BRANCH TREE [PARENT...] points BRANCH at a new commit of
# TREE, and resets the worktree when BRANCH is checked out.
commit_tree() {
    local dir="$1" branch="$2" tree="$3" c p args=()
    shift 3
    for p in "$@"; do
        args+=(-p "$p")
    done
    c="$(git -C "$dir" commit-tree "$tree" "${args[@]}" -m "commit on $branch")"
    git -C "$dir" update-ref "refs/heads/$branch" "$c"
    if [ "$(git -C "$dir" symbolic-ref HEAD)" = "refs/heads/$branch" ]; then
        git -C "$dir" reset -q --hard
    fi
}

# move DIR BRANCH OLD NEW renames OLD to NEW on BRANCH, content unchanged.
move() {
    local dir="$1" branch="$2" idx="$root/index.$$" blob tree
    blob="$(git -C "$dir" rev-parse "refs/heads/$branch:$3")"
    rm -f "$idx"
    GIT_INDEX_FILE="$idx" git -C "$dir" read-tree "refs/heads/$branch"
    GIT_INDEX_FILE="$idx" git -C "$dir" update-index --force-remove "$3"
    GIT_INDEX_FILE="$idx" git -C "$dir" update-index --add \
        --cacheinfo "100644,$blob,$4"
    tree="$(GIT_INDEX_FILE="$idx" git -C "$dir" write-tree)"
    rm -f "$idx"
    commit_tree "$dir" "$branch" "$tree" "refs/heads/$branch"
}

# merge DIR BRANCH OTHER [FILE TEXT] merges OTHER into BRANCH. With FILE, the
# merge commit adds FILE=TEXT that neither parent has, as a hand resolution
# can.
merge() {
    local dir="$1" branch="$2" other="$3" idx="$root/index.$$" tree blob
    tree="$(git -C "$dir" merge-tree --write-tree "$branch" "$other")"
    if [ $# -gt 3 ]; then
        rm -f "$idx"
        GIT_INDEX_FILE="$idx" git -C "$dir" read-tree "$tree"
        blob="$(printf '%s\n' "$5" | git -C "$dir" hash-object -w --stdin)"
        GIT_INDEX_FILE="$idx" git -C "$dir" update-index --add \
            --cacheinfo "100644,$blob,$4"
        tree="$(GIT_INDEX_FILE="$idx" git -C "$dir" write-tree)"
        rm -f "$idx"
    fi
    commit_tree "$dir" "$branch" "$tree" "refs/heads/$branch" "refs/heads/$other"
}

# reword DIR BRANCH MESSAGE replaces BRANCH's tip with a commit of the same
# tree and parents that carries MESSAGE.
reword() {
    local dir="$1" branch="$2" c p args=()
    for p in $(git -C "$dir" rev-parse "refs/heads/$branch^@"); do
        args+=(-p "$p")
    done
    c="$(printf '%s\n' "$3" | git -C "$dir" commit-tree \
           "refs/heads/$branch^{tree}" "${args[@]}")"
    git -C "$dir" update-ref "refs/heads/$branch" "$c"
}

# seed DIR BRANCH puts BRANCH on the origin without a push, so no hook runs,
# and fetches so the remote-tracking ref knows it.
seed() {
    git -C "$1.git" fetch -q "$1" "+refs/heads/$2:refs/heads/$2"
    git -C "$1" fetch -q origin
}

# check DESCRIPTION WANT DIR [--to REMOTE] PUSH-ARGS... runs the push to
# REMOTE, origin by default. WANT is "pushed" or "refused".
check() {
    local desc="$1" want="$2" dir="$3" remote=origin out got
    shift 3
    if [ "${1:-}" = --to ]; then
        remote="$2"
        shift 2
    fi
    if out="$(cd "$dir" && HOME="$root/home" git push -q "$remote" "$@" 2>&1)"; then
        got=pushed
    else
        got=refused
    fi
    last_out="$out"
    if [ "$got" = "$want" ]; then
        echo "ok    $desc"
        pass=$((pass + 1))
    else
        echo "FAIL  $desc: want $want, it was $got"
        printf '%s\n' "$out" | sed 's/^/      /'
        fail=$((fail + 1))
    fi
}

# The negative control: a clean push goes through, so the refusals below do
# not pass merely because every push is refused.
new_repo "$root/clean"
put "$root/clean" main b.txt "nothing to see"
check "a clean push goes through" pushed "$root/clean" main

new_repo "$root/clean-new"
put "$root/clean-new" topic b.txt "nothing to see"
check "a clean new branch goes through" pushed "$root/clean-new" topic

# switch DIR BRANCH checks BRANCH out, with no upstream.
switch() {
    git -C "$1" symbolic-ref HEAD "refs/heads/$2"
    git -C "$1" reset -q --hard
}

# A new branch: the remote side of the push is all zeros.
new_repo "$root/new"
put "$root/new" topic b.txt "see $key"
switch "$root/new" topic
check "a new branch carrying a shape hit is refused" refused "$root/new" topic

new_repo "$root/old"
put "$root/old" main b.txt "see $key"
check "an existing branch gaining a shape hit is refused" refused \
      "$root/old" main

new_repo "$root/term"
put "$root/term" main b.txt "see $term here"
check "a pushed commit carrying a term is refused" refused "$root/term" main

# git quotes a name like this one by default, and a quoted name matches no
# file when it is handed back as a path.
new_repo "$root/name"
put "$root/name" main "caf$(printf '\303\251').txt" "see $key"
check "a file with a non-ASCII name is scanned" refused "$root/name" main

# The ref pushed need not be the one checked out.
new_repo "$root/other"
put "$root/other" topic b.txt "see $key"
check "a branch that is not checked out is still scanned" refused \
      "$root/other" topic

# History publishes every commit, not only the tip's tree.
new_repo "$root/gone"
put "$root/gone" main b.txt "see $key"
put "$root/gone" main b.txt "clean again"
check "a hit added and removed inside the push is refused" refused \
      "$root/gone" main

# What is not being pushed is not scanned.
new_repo "$root/dirty"
put "$root/dirty" topic b.txt "nothing to see"
switch "$root/dirty" topic
printf 'see %s\n' "$key" > "$root/dirty/c.txt"
git -C "$root/dirty" add c.txt
check "a hit only in the index and worktree does not stop a push" pushed \
      "$root/dirty" topic

# A hit the origin already has is not this push's to refuse.
new_repo "$root/legacy"
put "$root/legacy" main b.txt "see $key"
seed "$root/legacy" main
put "$root/legacy" main c.txt "nothing to see"
check "a hit already on the origin is not scanned again" pushed \
      "$root/legacy" main

new_repo "$root/delete"
put "$root/delete" topic b.txt "nothing to see"
seed "$root/delete" topic
check "deleting a branch goes through" pushed "$root/delete" :topic

# The chain reads the ref lines itself, so it must hand them on to the
# repo-local hook.
new_repo "$root/local"
put "$root/local" main b.txt "nothing to see"
cat > "$root/local/.git/hooks/pre-push" <<EOF
#!/bin/sh
cat > "$root/local-stdin"
EOF
chmod +x "$root/local/.git/hooks/pre-push"
check "a push with a repo-local hook goes through" pushed "$root/local" main
if grep -q ' refs/heads/main ' "$root/local-stdin" 2>/dev/null; then
    echo "ok    the repo-local hook still gets the ref lines"
    pass=$((pass + 1))
else
    echo "FAIL  the repo-local hook still gets the ref lines: it got none"
    fail=$((fail + 1))
fi

# A line that begins with `++' shows as `+++' in the patch, like a header.
new_repo "$root/plus"
put "$root/plus" main b.txt "++ see $key"
check "an added line that starts with ++ is scanned" refused "$root/plus" main

# git quotes a name with a tab even with core.quotePath off.
new_repo "$root/tab"
put "$root/tab" main "a$(printf '\t')b.txt" "see $key"
check "a file with a tab in its name is scanned" refused "$root/tab" main

# A bare URL has no remote-tracking refs to rule commits out.
new_repo "$root/url"
put "$root/url" main b.txt "see $key"
check "a push to a bare URL carrying a hit is refused" refused \
      "$root/url" --to "$root/url.git" main

new_repo "$root/url-clean"
put "$root/url-clean" main b.txt "nothing to see"
check "a clean push to a bare URL goes through" pushed \
      "$root/url-clean" --to "$root/url-clean.git" main

# An empty remote serves no trees, so nothing is skipped.
new_repo "$root/empty"
put "$root/empty" main b.txt "see $key"
git init -q --bare "$root/empty-remote.git"
check "a push to an empty remote carrying a hit is refused" refused \
      "$root/empty" --to "$root/empty-remote.git" main

# The origin moves on with a commit this repo never fetched, so the remote
# side of the push names a commit that is not here.
for want in pushed refused; do
    dir="$root/force-$want"
    new_repo "$dir"
    commit_tree "$dir.git" main "$(git -C "$dir.git" rev-parse 'main^{tree}')" main
    if [ "$want" = pushed ]; then
        put "$dir" main b.txt "nothing to see"
        check "a clean force push over a commit not here goes through" pushed \
              "$dir" +main
    else
        put "$dir" main b.txt "see $key"
        check "a force push over a commit not here is scanned" refused \
              "$dir" +main
    fi
done

new_repo "$root/merge"
git -C "$root/merge" branch topic main
put "$root/merge" topic b.txt "nothing to see"
put "$root/merge" main c.txt "nothing to see"
merge "$root/merge" main topic d.txt "see $key"
check "a hit added by a merge resolution is refused" refused \
      "$root/merge" main

new_repo "$root/merge-clean"
git -C "$root/merge-clean" branch topic main
put "$root/merge-clean" topic b.txt "nothing to see"
put "$root/merge-clean" main c.txt "nothing to see"
merge "$root/merge-clean" main topic
check "a clean merge goes through" pushed "$root/merge-clean" main

# Moving a file adds no lines, so a hit it carried onto the origin stays the
# origin's.
new_repo "$root/rename"
put "$root/rename" main b.txt "see $key"
seed "$root/rename" main
move "$root/rename" main b.txt c.txt
check "renaming a file whose hit is already on the origin goes through" pushed \
      "$root/rename" main

new_repo "$root/cap"
put "$root/cap" main b.txt "one"
put "$root/cap" main b.txt "two"
put "$root/cap" main b.txt "three"
git -C "$root/cap" config scrub.pushMaxCommits 2
check "a push over the commit cap is refused" refused "$root/cap" main
git -C "$root/cap" config scrub.pushMaxCommits 3
check "a push the repo's raised cap allows goes through" pushed \
      "$root/cap" main

new_repo "$root/cap-bad"
put "$root/cap-bad" main b.txt "nothing to see"
git -C "$root/cap-bad" config scrub.pushMaxCommits lots
check "a malformed commit cap is refused" refused "$root/cap-bad" main

# not_shown DESCRIPTION asserts the last push printed no hit.
not_shown() {
    if grep -q "$key" <<<"$last_out"; then
        echo "FAIL  $1"
        fail=$((fail + 1))
    else
        echo "ok    $1"
        pass=$((pass + 1))
    fi
}

# git skips the remerge diff of a merge with three or more parents, and says
# so only on stderr. The octopus here adds d.txt, which no parent has.
for want in pushed refused; do
    dir="$root/octopus-$want"
    new_repo "$dir"
    base="$(git -C "$dir" rev-parse main)"
    put "$dir" x x.txt "nothing to see"
    put "$dir" y y.txt "nothing to see"
    put "$dir" main x.txt "nothing to see"
    put "$dir" main y.txt "nothing to see"
    if [ "$want" = refused ]; then
        put "$dir" main d.txt "see $key"
    fi
    commit_tree "$dir" main "$(git -C "$dir" rev-parse 'main^{tree}')" \
                "$base" refs/heads/x refs/heads/y
    if [ "$want" = refused ]; then
        check "a hit added by an octopus merge is refused" refused "$dir" main
    else
        check "a clean octopus merge goes through" pushed "$dir" main
    fi
done

new_repo "$root/msg"
put "$root/msg" main b.txt "nothing to see"
reword "$root/msg" main "fix the thing for $key"
check "a commit whose message has a hit is refused" refused "$root/msg" main
not_shown "a message hit is not printed"

new_repo "$root/msg-clean"
put "$root/msg-clean" main b.txt "nothing to see"
reword "$root/msg-clean" main "fix the thing

A body that names nothing."
check "a commit with a clean message goes through" pushed \
      "$root/msg-clean" main

new_repo "$root/fname"
put "$root/fname" main "see-$key.txt" "nothing to see"
reword "$root/fname" main "add a file"
check "an added file whose name is a hit is refused" refused "$root/fname" main
not_shown "a name hit is not printed"

new_repo "$root/fname-move"
put "$root/fname-move" main b.txt "nothing to see"
seed "$root/fname-move" main
move "$root/fname-move" main b.txt "see-$key.txt"
check "a file renamed to a name that is a hit is refused" refused \
      "$root/fname-move" main

# A rewrite that keeps each tree the origin serves publishes no new content.
# Each case rewrites a served commit whose file carries a hit, then force
# pushes it.
new_repo "$root/served"
put "$root/served" main b.txt "see $key"
seed "$root/served" main
reword "$root/served" main "say it again"
check "a message-only rewrite of a served tree goes through" pushed \
      "$root/served" +main
if grep -q '1 commit(s) carry a tree the remote already serves' <<<"$last_out"; then
    echo "ok    a skipped tree is counted on stderr"
    pass=$((pass + 1))
else
    echo "FAIL  a skipped tree is counted on stderr"
    printf '%s\n' "$last_out" | sed 's/^/      /'
    fail=$((fail + 1))
fi

new_repo "$root/served-url"
put "$root/served-url" main b.txt "see $key"
seed "$root/served-url" main
reword "$root/served-url" main "say it again"
check "a message-only rewrite pushed by URL goes through" pushed \
      "$root/served-url" --to "$root/served-url.git" +main

# A replace ref stands in a commit of the served tree for one with a new hit.
dir="$root/served-replace"
new_repo "$dir"
put "$dir" main b.txt "see $key"
seed "$dir" main
put "$dir" main c.txt "see $key again"
git -C "$dir" replace main "$(git -C "$dir" commit-tree \
    "$(git -C "$dir" rev-parse 'main~1^{tree}')" -p main~1 -m "looks served")"
check "a replace ref cannot make a new tree look served" refused "$dir" main

# With log.showSignature on, git adds a line about each signed commit even
# to a log with its own format.
if command -v ssh-keygen >/dev/null; then
    dir="$root/served-sig"
    new_repo "$dir"
    ssh-keygen -q -t ed25519 -N '' -C fixture -f "$root/sig-key"
    git -C "$dir" config gpg.format ssh
    git -C "$dir" config user.signingkey "$root/sig-key"
    git -C "$dir" config log.showSignature true
    put "$dir" main b.txt "see $key"
    git -C "$dir" update-ref refs/heads/main "$(git -C "$dir" commit-tree -S \
        "$(git -C "$dir" rev-parse 'main^{tree}')" -p main~1 -m "signed")"
    seed "$dir" main
    git -C "$dir" update-ref refs/heads/main "$(git -C "$dir" commit-tree -S \
        "$(git -C "$dir" rev-parse 'main^{tree}')" -p main~1 -m "signed again")"
    check "a signed message-only rewrite with showSignature goes through" pushed \
          "$dir" +main
else
    echo "skip  a signed message-only rewrite with showSignature: no ssh-keygen"
fi

new_repo "$root/served-msg"
put "$root/served-msg" main b.txt "see $key"
seed "$root/served-msg" main
reword "$root/served-msg" main "say it again for $key"
check "a served tree still has its new message scanned" refused \
      "$root/served-msg" +main

new_repo "$root/served-new"
put "$root/served-new" main b.txt "see $key"
seed "$root/served-new" main
put "$root/served-new" main c.txt "nothing to see"
commit_tree "$root/served-new" main "$(git -C "$root/served-new" rev-parse 'main^{tree}')" \
            "$(git -C "$root/served-new" rev-parse main~2)"
check "a rewrite with a new tree is scanned whole" refused \
      "$root/served-new" +main

# An origin branch whose history is missing a commit here makes the served
# trees unlistable. It is older than the served commit, so the listing names
# the served tree before it fails, and only discarding that partial list
# scans the commit.
dir="$root/served-fail"
new_repo "$dir"
put "$dir" main b.txt "see $key"
seed "$dir" main
GIT_COMMITTER_DATE='2000-01-01T00:00:00Z' \
    commit_tree "$dir" old "$(git -C "$dir" rev-parse 'main^{tree}')"
lost="$(git -C "$dir" rev-parse old)"
GIT_COMMITTER_DATE='2000-01-02T00:00:00Z' \
    commit_tree "$dir" old "$(git -C "$dir" rev-parse 'main^{tree}')" old
seed "$dir" old
rm "$dir/.git/objects/${lost:0:2}/${lost:2}"
reword "$dir" main "say it again"
check "trees that cannot be listed mean every commit is scanned" refused \
      "$dir" +main
if grep -q 'scanning every commit' <<<"$last_out"; then
    echo "ok    the scan says why it scanned every commit"
    pass=$((pass + 1))
else
    echo "FAIL  the scan says why it scanned every commit"
    printf '%s\n' "$last_out" | sed 's/^/      /'
    fail=$((fail + 1))
fi

# The pre-commit half, run straight against a staged set, as git would run it.
# precommit DESCRIPTION WANT DIR runs the hook in DIR. WANT is "passed" or
# "refused".
precommit() {
    local desc="$1" want="$2" dir="$3" out got
    if out="$(cd "$dir" && HOME="$root/home" "$hooks/pre-commit" 2>&1)"; then
        got=passed
    else
        got=refused
    fi
    # Other pre-commit checks can refuse too, so a refusal counts only when
    # the scrub made it.
    if [ "$got" = refused ] && ! grep -q '^scrub: refusing' <<<"$out"; then
        got="refused by another check"
    fi
    if [ "$got" = "$want" ]; then
        echo "ok    $desc"
        pass=$((pass + 1))
    else
        echo "FAIL  $desc: want $want, it was $got"
        printf '%s\n' "$out" | sed 's/^/      /'
        fail=$((fail + 1))
    fi
}

# stage DIR FILE TEXT writes FILE and stages it, as the author the identity
# check wants.
stage() {
    git -C "$1" config user.name "David Greene"
    git -C "$1" config user.email "dag@obbligato.org"
    printf '%s\n' "$3" > "$1/$2"
    git -C "$1" add -- "$2"
}

new_repo "$root/pc-clean"
stage "$root/pc-clean" b.txt "nothing to see"
precommit "pre-commit: a clean staged change passes" passed "$root/pc-clean"

new_repo "$root/pc-plus"
stage "$root/pc-plus" b.txt "++ see $key"
precommit "pre-commit: a staged line that starts with ++ is scanned" refused \
          "$root/pc-plus"

new_repo "$root/pc-tab"
stage "$root/pc-tab" "a$(printf '\t')b.txt" "see $key"
precommit "pre-commit: a staged file with a tab in its name is scanned" refused \
          "$root/pc-tab"

new_repo "$root/pc-name"
stage "$root/pc-name" "see-$key.txt" "nothing to see"
precommit "pre-commit: a staged file whose name is a hit is refused" refused \
          "$root/pc-name"

# The extract-check arm. A stub stands in for extract-check.sh in most cases,
# so they test when the hook runs it and what it hands over. It logs its
# layer, the name of its root and its term list. It exits 1 when the tree it
# reads holds the word in ec_hit, and otherwise with the code in ec-rc.
ec_log="$root/ec-log"
ec_old="$root/home/.claude/skills-personal/bin/extract-check.sh"
ec_new="$root/home/.claude/bin/extract-check.sh"
base_url="git@github.com:greened/coding-agent-recipes.git"
private_url="git@github.com:greened/agent-recipes-personal.git"
ec_hit="ec""-hit"
base_conf="name = base
order = 10
may_reference = base"
private_conf="name = personal-private
order = 20
may_reference = base personal-private"
ec_restore="restore layer.conf to match the [a-z-]+ line of .*tiers\.conf\. A meant change goes in tiers\.conf in the agent config, then pull it and push again\.$"

# The hook reads tiers.conf through the tier_vocab.py beside the tool, so the
# stub gets a copy of the real one.
ec_tv="$(layout_tool tier_vocab.py 2>/dev/null || true)"
if [ -z "$ec_tv" ] || [ ! -f "$ec_tv" ]; then
    echo "FAIL  extract-check: no tier_vocab.py at ${ec_tv:-the layout path} to test the arm with"
    exit 1
fi

# ec_stub PATH installs the stub at PATH, and a tiers.conf of the two
# layers where the hook looks for the installed one.
ec_stub() {
    mkdir -p "$(dirname "$1")"
    ec_tiers "$(dirname "$(dirname "$1")")/tiers.conf"
    cp "$ec_tv" "$(dirname "$1")/tier_vocab.py"
    cat > "$1" <<EOF
#!/usr/bin/env bash
printf '%s %s %s\n' "\$1" "\$(basename "\$EXTRACT_ROOT")" "\$SCRUB_TERMS" >> "$ec_log"
! grep -rqF "$ec_hit" "\$EXTRACT_ROOT" || exit 1
exit "\$(cat "$root/ec-rc")"
EOF
}

# ec_tiers PATH writes a tiers.conf of the two layers at PATH. A second
# argument of noscan leaves out the scan line, and baseonly leaves out the
# personal-private layer.
ec_tiers() {
    if [ "${2:-}" = baseonly ]; then
        printf '%s\n' "layer base 10 base" "tag base base 0" "default base" "scan base" > "$1"
        return
    fi
    printf '%s\n' "layer base 10 base" \
        "layer personal-private 20 base personal-private" \
        "tag base base 0" "default base" > "$1"
    [ "${2:-}" = noscan ] || printf '%s\n' "scan base personal-private" >> "$1"
}

# ec_mode ANSWER installs a detector that prints ANSWER.
ec_mode() {
    mkdir -p "$root/home/.claude/bin"
    printf '#!/bin/sh\necho %s\n' "$1" > "$root/home/.claude/bin/layout-mode"
    chmod +x "$root/home/.claude/bin/layout-mode"
}

# ec_reset RC removes every stub, its tiers.conf and the detector, empties
# the log, and installs a detector that answers new, since the arm runs in
# that layout alone. The stub, once installed, exits RC.
ec_reset() {
    rm -f "$ec_old" "$ec_new" "$root/home/.claude/bin/layout-mode" "$ec_log" \
        "$root/home/.claude/skills-personal/tiers.conf" "$root/home/.claude/tiers.conf"
    : > "$ec_log"
    printf '%s\n' "$1" > "$root/ec-rc"
    ec_mode new
}

# new_layer DIR ORIGIN CONF makes a repo whose origin is ORIGIN and whose
# pushes go to the bare DIR.git. Its one commit holds a layer.conf of CONF,
# or a plain file when CONF is empty, and the push target and origin/HEAD
# already have it. Nothing ever fetches from ORIGIN.
new_layer() {
    local dir="$1"
    mkdir -p "$(dirname "$dir")"
    git init -q --bare "$dir.git"
    git init -q -b main "$dir"
    git -C "$dir" config core.hooksPath "$hooks"
    git -C "$dir" config realm.workFile "$realm"
    git -C "$dir" config scrub.termsFile "$terms"
    git -C "$dir" config user.name "Test Person"
    git -C "$dir" config user.email "test@example.com"
    git -C "$dir" remote add origin "$2"
    git -C "$dir" config remote.origin.pushurl "$dir.git"
    if [ -n "$3" ]; then
        put "$dir" main layer.conf "$3"
    else
        put "$dir" main a.txt "a"
    fi
    git -C "$dir.git" fetch -q "$dir" "+refs/heads/main:refs/heads/main"
    git -C "$dir" update-ref refs/remotes/origin/main main
    git -C "$dir" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
}

# The other layers are plain dirs the machine file lists. Each is a whole
# layer tree, so the real extract-check.sh can read it. The
# personal-private one holds the memory note-x.
P="$root/home/projects"
ec_machine="$root/home/.config/agent-recipes/layers"
ec_other() {
    mkdir -p "$1"
    printf '%s\n' "name = $2" "order = $3" "may_reference = $4" > "$1/layer.conf"
    : > "$1/MANIFEST"
}
ec_other "$P/agent-recipes-personal" personal-private 20 "base personal-private"
mkdir -p "$P/agent-recipes-personal/memory/proj"
printf 'a note\n' > "$P/agent-recipes-personal/memory/proj/note-x.md"
ec_other "$P/coding-agent-recipes/main" base 10 base
mkdir -p "$(dirname "$ec_machine")"
printf '%s\n' "# a comment" "$P/coding-agent-recipes/main" "" \
    "$P/agent-recipes-personal git@example.com:someone/agent-recipes-personal.git" \
    > "$ec_machine"

# ec_ran WANT DESCRIPTION checks the stub log against WANT: `no` means no run
# occurred, otherwise WANT is the expected logged lines.
ec_ran() {
    local got
    got="$(cat "$ec_log")"
    if { [ "$1" = no ] && [ -z "$got" ]; } || [ "$got" = "$1" ]; then
        echo "ok    $2"
        pass=$((pass + 1))
    else
        echo "FAIL  $2: want ${1}, the stub logged: ${got:-nothing}"
        fail=$((fail + 1))
    fi
}

# ec_said PATTERN DESCRIPTION asserts the last push printed PATTERN.
ec_said() {
    if grep -qE "$1" <<< "$last_out"; then
        echo "ok    $2"
        pass=$((pass + 1))
    else
        echo "FAIL  $2: no /$1/ in:"
        printf '%s\n' "$last_out" | sed 's/^/      /'
        fail=$((fail + 1))
    fi
}

# ec_refusal asserts the last push's refusal carries both lines: the
# problem, then the fix.
ec_refusal() {
    if grep -qE "^extract-check: $1.*, so refusing\.$" <<< "$last_out" &&
       grep -qE "^extract-check: $2" <<< "$last_out"; then
        echo "ok    $3"
        pass=$((pass + 1))
    else
        echo "FAIL  $3: no /$1/ then /$2/ in:"
        printf '%s\n' "$last_out" | sed 's/^/      /'
        fail=$((fail + 1))
    fi
}

# ec_clean DESCRIPTION asserts the last push left TMPDIR empty, so the arm
# and the scrub both removed their temp dirs.
ec_tmpd="$root/ec-tmp"
mkdir -p "$ec_tmpd"
ec_clean() {
    if [ -z "$(ls -A "$ec_tmpd")" ]; then
        echo "ok    $1"
        pass=$((pass + 1))
    else
        echo "FAIL  $1: left $(ls -A "$ec_tmpd" | tr '\n' ' ')"
        fail=$((fail + 1))
    fi
}

L="$root/layers"

ec_reset 0
ec_stub "$ec_new"
new_layer "$L/base" "$base_url" "$base_conf"
put "$L/base" main b.txt "nothing to see"
check "extract-check: a clean base push goes through" pushed "$L/base" main
ec_ran "base base $terms" "extract-check: the base layer is checked"

ec_reset 1
ec_stub "$ec_new"
new_layer "$L/base-hit" "$base_url" "$base_conf"
put "$L/base-hit" main b.txt "nothing to see"
check "extract-check: a hit refuses the push" refused "$L/base-hit" main
ec_refusal "the base layer did not pass" "fix the hits or the error listed above" \
           "extract-check: a hit says how to proceed"

ec_reset 2
ec_stub "$ec_new"
new_layer "$L/base-err" "$base_url" "$base_conf"
put "$L/base-err" main b.txt "nothing to see"
check "extract-check: a setup error refuses the push" refused "$L/base-err" main
ec_refusal "the base layer did not pass" "fix the hits or the error listed above" \
           "extract-check: a setup error says how to proceed"

ec_reset 0
ec_stub "$ec_new"
new_layer "$root/own-private/private" "$private_url" "$private_conf"
put "$root/own-private/private" main b.txt "nothing to see"
check "extract-check: a personal-private push goes through" pushed "$root/own-private/private" main
ec_ran "personal-private personal-private $terms" \
       "extract-check: the personal-private layer is checked as itself"

ec_reset 0
ec_stub "$ec_new"
new_layer "$root/url-private/private" "$private_url" "$base_conf"
put "$root/url-private/private" main b.txt "nothing to see"
check "extract-check: a base layer.conf pushed to the personal-private URL is refused" refused \
      "$root/url-private/private" main
ec_refusal "the layer.conf in [0-9a-f]{12} does not match the personal-private line" "$ec_restore" \
           "extract-check: the layer comes from the URL, not from layer.conf"

ec_reset 1
ec_stub "$ec_new"
new_layer "$L/case" "git@github.com:Greened/Coding-Agent-Recipes" "$base_conf"
put "$L/case" main b.txt "nothing to see"
check "extract-check: the URL match ignores case and .git" refused "$L/case" main

ec_reset 1
ec_stub "$ec_new"
new_layer "$L/other" "git@github.com:greened/other.git" "$base_conf"
put "$L/other" main b.txt "nothing to see"
check "extract-check: another repo is not checked" pushed "$L/other" main
ec_ran no "extract-check: another repo never runs it"

ec_reset 1
ec_stub "$ec_new"
new_layer "$L/to/greened/coding-agent-recipes" "git@github.com:greened/other.git" \
          "$base_conf"
put "$L/to/greened/coding-agent-recipes" main b.txt "nothing to see"
check "extract-check: a push to a layer URL is checked" refused \
      "$L/to/greened/coding-agent-recipes" main

ec_reset 0
ec_stub "$ec_new"
new_layer "$L/cross/greened/agent-recipes-personal" "$base_url" "$base_conf"
put "$L/cross/greened/agent-recipes-personal" main b.txt "nothing to see"
check "extract-check: an origin and a push URL of two layers are refused" refused \
      "$L/cross/greened/agent-recipes-personal" main
ec_refusal "the origin is the base layer" "push each layer from its own clone" \
           "extract-check: a layer mismatch says how to fix it"

ec_reset 0
ec_stub "$ec_new"
new_layer "$L/noterms" "$base_url" "$base_conf"
git -C "$L/noterms" config scrub.termsFile "$root/no-terms"
git -C "$L/noterms" config scrub.allowNoTerms true
put "$L/noterms" main b.txt "nothing to see"
check "extract-check: no term list refuses the push" refused "$L/noterms" main
ec_said '^extract-check: no readable term list' \
        "extract-check: the refusal is its own, not the scrub's"
ec_refusal "no readable term list" "put the term list at .*git config scrub\.termsFile" \
           "extract-check: no term list says how to fix it"

ec_reset 0
new_layer "$L/notool" "$base_url" "$base_conf"
put "$L/notool" main b.txt "nothing to see"
check "extract-check: no extract-check.sh refuses the push" refused "$L/notool" main
ec_refusal "no extract-check.sh at" "pull the agent config" \
           "extract-check: no extract-check.sh says how to fix it"

ec_reset 0
ec_stub "$ec_new"
new_layer "$root/own-new/new" "$base_url" "$base_conf"
put "$root/own-new/new" main b.txt "nothing to see"
check "extract-check: the new layout runs the one in ~/.claude/bin" pushed "$root/own-new/new" main
ec_ran "base base $terms" "extract-check: the new layout checks the pushed tree too"

ec_reset 0
ec_stub "$ec_old"
new_layer "$L/new-old" "$base_url" "$base_conf"
put "$L/new-old" main b.txt "nothing to see"
check "extract-check: the new layout never runs the old path" refused \
      "$L/new-old" main

for answer in broken newer; do
    ec_reset 0
    ec_stub "$ec_old"
    ec_stub "$ec_new"
    ec_mode "$answer"
    new_layer "$L/mode-$answer" "$base_url" "$base_conf"
    put "$L/mode-$answer" main b.txt "nothing to see"
    check "extract-check: a detector answer of $answer refuses the push" refused \
          "$L/mode-$answer" main
    ec_ran no "extract-check: a detector answer of $answer runs nothing"
    ec_refusal "the agent config layout is broken" "run ~/\.claude/bin/layout-mode" \
               "extract-check: a detector answer of $answer says how to fix it"
done

# Old layout: arm 6 does not run, with or without a layer.conf in the tip,
# and with no detector or one that answers old. The stub sits on the old
# path and would refuse the hit in the tip, so a push that goes through
# shows it never ran.
for ec_det in none old; do
    for ec_c in with without; do
        ec_reset 1
        rm -f "$root/home/.claude/bin/layout-mode"
        [ "$ec_det" = none ] || ec_mode old
        ec_stub "$ec_old"
        ec_d="$L/old-$ec_det-$ec_c"
        if [ "$ec_c" = with ]; then
            new_layer "$ec_d" "$base_url" "$private_conf"
        else
            new_layer "$ec_d" "$base_url" ""
        fi
        put "$ec_d" main b.txt "see $ec_hit"
        check "old layout: arm 6 does not run, the push goes through (tip $ec_c layer.conf, detector $ec_det)" \
              pushed "$ec_d" main
        ec_ran no "old layout: arm 6 runs nothing (tip $ec_c layer.conf, detector $ec_det)"
    done
done

ec_reset 0
ec_stub "$ec_new"
new_layer "$L/prelayer-known" "$base_url" ""
put "$L/prelayer-known" main b.txt "nothing to see"
check "extract-check: a layer tree with no layer.conf is refused" refused \
      "$L/prelayer-known" main
ec_refusal "[0-9a-f]{12} has no layer.conf" "$ec_restore" \
           "extract-check: a layer tree with no layer.conf says how to fix it"

# Deleting layer.conf must not turn the check off.
ec_reset 0
ec_stub "$ec_new"
new_layer "$L/dropconf" "$base_url" "$base_conf"
put "$L/dropconf" main b.txt "see $ec_hit"
ec_idx="$root/index.$$"
rm -f "$ec_idx"
GIT_INDEX_FILE="$ec_idx" git -C "$L/dropconf" read-tree main
GIT_INDEX_FILE="$ec_idx" git -C "$L/dropconf" update-index --force-remove layer.conf
commit_tree "$L/dropconf" main "$(GIT_INDEX_FILE="$ec_idx" git -C "$L/dropconf" write-tree)" main
rm -f "$ec_idx"
check "extract-check: a tip that deletes layer.conf is refused" refused \
      "$L/dropconf" main
ec_refusal "[0-9a-f]{12} has no layer.conf" "$ec_restore" \
           "extract-check: a deleted layer.conf says how to fix it"

ec_reset 0
ec_stub "$ec_new"
ec_tiers "$root/home/.claude/tiers.conf" baseonly
new_layer "$L/unknown" "$private_url" "$private_conf"
put "$L/unknown" main b.txt "nothing to see"
check "extract-check: a layer tiers.conf has no line for is refused" refused "$L/unknown" main
ec_refusal "[^ ]*tiers\.conf has no line for the personal-private layer" \
           "add the personal-private layer to tiers\.conf in the agent config, pull it, then push again\.$" \
           "extract-check: an unknown layer says how to fix it"
ec_ran no "extract-check: an unknown layer runs nothing"

# ec_conf_mode DIR MODE replaces layer.conf on main with an entry of MODE.
ec_conf_mode() {
    local idx="$root/index.$$" blob
    blob="$(git -C "$1" rev-parse main:layer.conf)"
    rm -f "$idx"
    GIT_INDEX_FILE="$idx" git -C "$1" read-tree main
    GIT_INDEX_FILE="$idx" git -C "$1" update-index --cacheinfo "$2,$blob,layer.conf"
    commit_tree "$1" main "$(GIT_INDEX_FILE="$idx" git -C "$1" write-tree)" main
    rm -f "$idx"
}
for ec_m in 120000 100755; do
    ec_reset 0
    ec_stub "$ec_new"
    new_layer "$L/mode-$ec_m" "$base_url" "$base_conf"
    ec_conf_mode "$L/mode-$ec_m" "$ec_m"
    check "extract-check: a layer.conf of mode $ec_m is refused" refused "$L/mode-$ec_m" main
    ec_refusal "layer\.conf in [0-9a-f]{12} is not a regular file" "make layer\.conf a plain file with mode 100644" \
               "extract-check: a layer.conf of mode $ec_m says how to fix it"
    ec_ran no "extract-check: a layer.conf of mode $ec_m runs nothing"
done

ec_reset 1
ec_stub "$ec_new"
new_layer "$L/new-prelayer" "$base_url" ""
put "$L/new-prelayer" main b.txt "nothing to see"
check "extract-check: the new layout checks a tree with no layer.conf" refused \
      "$L/new-prelayer" main

ec_reset 0
ec_stub "$ec_new"
new_layer "$L/nothead" "$base_url" "$base_conf"
git -C "$L/nothead" branch topic main
put "$L/nothead" topic b.txt "nothing to see"
TMPDIR="$ec_tmpd" check "extract-check: a clean push of a commit not checked out goes through" \
      pushed "$L/nothead" topic
ec_clean "extract-check: a push that passes leaves no temp dir"
ec_ran "base base $terms" "extract-check: a commit not checked out is checked"

ec_reset 0
ec_stub "$ec_new"
new_layer "$L/nothead-hit" "$base_url" "$base_conf"
git -C "$L/nothead-hit" branch topic main
put "$L/nothead-hit" topic b.txt "see $ec_hit"
TMPDIR="$ec_tmpd" check "extract-check: a hit in a commit not checked out refuses the push" \
      refused "$L/nothead-hit" topic
ec_clean "extract-check: a refused push leaves no temp dir"
ec_refusal "the base layer did not pass in [0-9a-f]{12}" "fix the hits or the error listed above" \
           "extract-check: a hit beside a clean worktree says how to proceed"

ec_reset 0
ec_stub "$ec_new"
new_layer "$L/dirty" "$base_url" "$base_conf"
put "$L/dirty" main b.txt "nothing to see"
printf 'see %s\n' "$ec_hit" > "$L/dirty/c.txt"
printf 'see %s\n' "$ec_hit" > "$L/dirty/b.txt"
check "extract-check: a clean commit pushed from a dirty worktree goes through" pushed \
      "$L/dirty" main
ec_ran "base base $terms" "extract-check: a dirty worktree is not what is checked"

# A pushed .gitattributes that re-encodes the file could hide the hit from
# an export scan, unless the export reads no attributes.
ec_reset 0
ec_stub "$ec_new"
new_layer "$L/attr" "$base_url" "$base_conf"
put "$L/attr" main .gitattributes "b.txt working-tree-encoding=UTF-16"
put "$L/attr" main b.txt "see $ec_hit"
check "extract-check: a hit under a pushed working-tree-encoding of UTF-16 is refused" refused \
      "$L/attr" main
ec_refusal "the base layer did not pass in [0-9a-f]{12}" "fix the hits or the error listed above" \
           "extract-check: a hit under a pushed encoding says how to proceed"

# A push of a commit by its name, which no branch here points at.
ec_reset 0
ec_stub "$ec_new"
new_layer "$L/bysha" "$base_url" "$base_conf"
git -C "$L/bysha" branch side main
put "$L/bysha" side b.txt "see $ec_hit"
ec_bad="$(git -C "$L/bysha" rev-parse side)"
git -C "$L/bysha" branch -q -D side
check "extract-check: a hit pushed by its name to a branch refuses the push" refused \
      "$L/bysha" "$ec_bad:refs/heads/x"
ec_ran "base base $terms" "extract-check: a push by name is checked"
ec_reset 0
ec_stub "$ec_new"
git -C "$L/bysha" branch side main
put "$L/bysha" side b.txt "nothing to see"
ec_good="$(git -C "$L/bysha" rev-parse side)"
git -C "$L/bysha" branch -q -D side
check "extract-check: a clean commit pushed by its name goes through" pushed \
      "$L/bysha" "$ec_good:refs/heads/x"

ec_reset 0
ec_stub "$ec_new"
new_layer "$L/twice" "$base_url" "$base_conf"
git -C "$L/twice" branch topic main
put "$L/twice" main b.txt "nothing to see"
put "$L/twice" topic c.txt "nothing to see"
git -C "$L/twice" branch same main
check "extract-check: a push of three refs goes through" pushed \
      "$L/twice" main topic same
ec_ran "base base $terms
base base $terms" "extract-check: each distinct tip is checked once"

# A path git refuses to write makes the export fail.
ec_reset 0
ec_stub "$ec_new"
new_layer "$L/noexport" "$base_url" "$base_conf"
ec_blob="$(printf 'x\n' | git -C "$L/noexport" hash-object -w --stdin)"
ec_sub="$(printf '100644 blob %s\tx\n' "$ec_blob" | git -C "$L/noexport" mktree)"
ec_tree="$( { git -C "$L/noexport" ls-tree main
              printf '040000 tree %s\t.git\n' "$ec_sub"; } | git -C "$L/noexport" mktree)"
# Not through commit_tree, whose reset would refuse the same path.
git -C "$L/noexport" update-ref refs/heads/main \
    "$(git -C "$L/noexport" commit-tree "$ec_tree" -p main -m "add .git")"
check "extract-check: a tree that cannot be exported refuses the push" refused \
      "$L/noexport" main
ec_refusal "cannot export the tree of [0-9a-f]{12}" "fix the git error above" \
           "extract-check: an export failure says how to proceed"
ec_ran no "extract-check: an export failure runs nothing"

ec_reset 0
ec_stub "$ec_new"
new_layer "$L/alone" "$base_url" "$base_conf"
put "$L/alone" main b.txt "nothing to see"
mv "$P/agent-recipes-personal" "$root/away"
check "extract-check: a listed layer that is not there refuses the push" refused "$L/alone" main
mv "$root/away" "$P/agent-recipes-personal"
ec_refusal "$ec_machine lists $P/agent-recipes-personal, which has no layer.conf" \
           "clone the layer there, or correct the path" \
           "extract-check: a listed layer that is not there says how to proceed"
ec_ran no "extract-check: a listed layer that is not there runs nothing"

ec_reset 0
ec_stub "$ec_new"
new_layer "$L/unlisted" "$base_url" "$base_conf"
put "$L/unlisted" main b.txt "nothing to see"
cp "$ec_machine" "$root/machine-saved"
grep -v agent-recipes-personal "$root/machine-saved" > "$ec_machine"
check "extract-check: an unlisted other layer refuses the push" refused "$L/unlisted" main
mv "$root/machine-saved" "$ec_machine"
ec_refusal "$ec_machine lists no tree of the personal-private layer" "clone the missing layer and list each layer there" \
           "extract-check: an unlisted other layer says how to proceed"
ec_ran no "extract-check: an unlisted other layer runs nothing"

ec_reset 0
ec_stub "$ec_new"
new_layer "$L/no-eol" "$base_url" "$base_conf"
put "$L/no-eol" main b.txt "nothing to see"
cp "$ec_machine" "$root/machine-saved"
printf '%s\n%s' "$P/coding-agent-recipes/main" "$P/agent-recipes-personal" > "$ec_machine"
check "extract-check: a last line with no newline still counts" pushed "$L/no-eol" main
mv "$root/machine-saved" "$ec_machine"
ec_ran "base base $terms" "extract-check: a last line with no newline is checked"

ec_reset 0
ec_stub "$ec_new"
new_layer "$L/extra-field" "$base_url" "$base_conf"
put "$L/extra-field" main b.txt "nothing to see"
cp "$ec_machine" "$root/machine-saved"
printf '%s\n' "$P/agent-recipes-personal url # a note" >> "$ec_machine"
check "extract-check: a machine-file line past its two fields refuses the push" refused \
      "$L/extra-field" main
mv "$root/machine-saved" "$ec_machine"
ec_refusal "$ec_machine has more than a path and a URL on the $P/agent-recipes-personal line" \
           "list each layer there" \
           "extract-check: a machine-file line past its two fields says how to proceed"

if [ "$(id -u)" != 0 ]; then
    ec_reset 0
    ec_stub "$ec_new"
    new_layer "$L/unreadable" "$base_url" "$base_conf"
    put "$L/unreadable" main b.txt "nothing to see"
    chmod 000 "$ec_machine"
    check "extract-check: an unreadable machine file refuses the push" refused "$L/unreadable" main
    chmod 644 "$ec_machine"
    ec_refusal "no readable machine file at $ec_machine" "list each layer there" \
               "extract-check: an unreadable machine file says how to proceed"
fi

ec_reset 0
ec_stub "$ec_new"
new_layer "$L/dup" "$base_url" "$base_conf"
put "$L/dup" main b.txt "nothing to see"
ec_other "$P/zz-second/main" personal-private 20 "base personal-private"
cp "$ec_machine" "$root/machine-saved"
printf '%s\n' "$P/zz-second/main" >> "$ec_machine"
check "extract-check: two trees of another layer refuse the push" refused "$L/dup" main
mv "$root/machine-saved" "$ec_machine"
rm -rf "$P/zz-second"
ec_refusal "$ec_machine lists two trees of the personal-private layer" \
           "keep one line for each layer there" \
           "extract-check: two trees of a layer say how to proceed"

ec_reset 0
ec_stub "$ec_new"
new_layer "$L/no-machine" "$base_url" "$base_conf"
put "$L/no-machine" main b.txt "nothing to see"
mv "$ec_machine" "$root/machine-saved"
check "extract-check: a missing machine file refuses the push" refused "$L/no-machine" main
mv "$root/machine-saved" "$ec_machine"
ec_refusal "no readable machine file at $ec_machine" "list each layer there" \
           "extract-check: a missing machine file says how to proceed"
ec_ran no "extract-check: a missing machine file runs nothing"

ec_reset 0
ec_stub "$ec_new"
new_layer "$L/rel-machine" "$base_url" "$base_conf"
put "$L/rel-machine" main b.txt "nothing to see"
cp "$ec_machine" "$root/machine-saved"
printf '%s\n' "projects/agent-recipes-personal" >> "$ec_machine"
check "extract-check: a relative path in the machine file refuses the push" refused \
      "$L/rel-machine" main
mv "$root/machine-saved" "$ec_machine"
ec_refusal "$ec_machine names projects/agent-recipes-personal, which is not an absolute path" \
           "list each layer there" \
           "extract-check: a relative machine-file path says how to proceed"
ec_ran no "extract-check: a relative machine-file path runs nothing"

# A push from a dev worktree of a git-dev umbrella.
ec_reset 0
ec_stub "$ec_new"
new_layer "$L/umb-src" "$base_url" "$base_conf"
U="$P/base-umbrella"
git clone -q --bare "$L/umb-src" "$U/.base-umbrella.git"
git -C "$U/.base-umbrella.git" worktree add -q "$U/main" main
git -C "$U/.base-umbrella.git" worktree add -q -b compose "$U/compose" main
git -C "$U/compose" config core.hooksPath "$hooks"
git -C "$U/compose" config scrub.termsFile "$terms"
git -C "$U/compose" config realm.workFile "$realm"
git -C "$U/compose" config user.name "Test Person"
git -C "$U/compose" config user.email "test@example.com"
git -C "$U/compose" remote set-url origin "$base_url"
git -C "$U/compose" config remote.origin.pushurl "$L/umb-src.git"
git -C "$U/compose" update-ref refs/remotes/origin/main main
git -C "$U/compose" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
put "$U/compose" compose b.txt "nothing to see"
check "extract-check: a clean push from a dev worktree of an umbrella goes through" pushed \
      "$U/compose" compose
ec_ran "base base $terms" "extract-check: the umbrella's dev worktree is what is checked"

ec_reset 0
ec_stub "$ec_new"
new_layer "$L/same-conf" "$base_url" "$base_conf"
put "$L/same-conf" main b.txt "nothing to see"
check "extract-check: a layer.conf that matches tiers.conf goes through" pushed "$L/same-conf" main

ec_reset 0
ec_stub "$ec_new"
new_layer "$L/widen" "$base_url" "$base_conf"
put "$L/widen" main layer.conf "name = base
order = 10
may_reference = base personal-private"
check "extract-check: a widened may_reference refuses the push" refused "$L/widen" main
ec_ran no "extract-check: a widened may_reference runs nothing"
ec_said '^extract-check: layer\.conf has name = base, order = 10, may_reference = base personal-private$' \
        "extract-check: the refusal shows what differs"
ec_refusal "the layer.conf in [0-9a-f]{12} does not match the base line of .*tiers\.conf" "$ec_restore" \
           "extract-check: a changed layer.conf says how to proceed"

# Local remote-tracking refs are untrusted, so moving them has no
# effect.
ec_reset 0
ec_stub "$ec_new"
new_layer "$L/movehead" "$base_url" "$base_conf"
git -C "$L/movehead" branch wide main
put "$L/movehead" wide layer.conf "name = base
order = 10
may_reference = base personal-private"
git -C "$L/movehead" update-ref refs/remotes/origin/main wide
check "extract-check: a widened layer.conf on origin/HEAD still refuses the push" refused \
      "$L/movehead" wide
ec_refusal "the layer.conf in [0-9a-f]{12} does not match the base line" "$ec_restore" \
           "extract-check: a moved origin/HEAD does not change the refusal"
put "$L/movehead" main b.txt "nothing to see"
check "extract-check: a matching layer.conf goes through whatever origin/HEAD holds" pushed \
      "$L/movehead" main
git -C "$L/movehead" symbolic-ref -d refs/remotes/origin/HEAD
put "$L/movehead" main c.txt "nothing to see"
check "extract-check: a matching layer.conf goes through with no origin/HEAD" pushed \
      "$L/movehead" main

ec_reset 0
ec_stub "$ec_new"
new_layer "$L/firstconf" "$base_url" ""
git -C "$L/firstconf" branch topic main
put "$L/firstconf" topic layer.conf "$base_conf"
check "extract-check: a first layer.conf that matches tiers.conf goes through" pushed \
      "$L/firstconf" topic

# A push from the bare root of an umbrella, which has no work tree.
ec_reset 0
ec_stub "$ec_new"
new_layer "$L/bare-src" "$base_url" "$base_conf"
ec_u="$root/bare-umb"
git clone -q --bare "$L/bare-src" "$ec_u/.bare-umb.git"
printf 'gitdir: ./.bare-umb.git\n' > "$ec_u/.git"
git -C "$ec_u" config core.hooksPath "$hooks"
git -C "$ec_u" config scrub.termsFile "$terms"
git -C "$ec_u" config realm.workFile "$realm"
git -C "$ec_u" config user.name "Test Person"
git -C "$ec_u" config user.email "test@example.com"
git -C "$ec_u" remote set-url origin "$base_url"
git -C "$ec_u" config remote.origin.pushurl "$L/bare-src.git"
git -C "$ec_u" worktree add -q "$ec_u/main" main
git -C "$ec_u" branch side main
put "$ec_u" side b.txt "nothing to see"
check "extract-check: a clean push from the bare root of an umbrella goes through" pushed \
      "$ec_u" side
ec_ran "base base $terms" "extract-check: a push from the bare root is checked"
put "$ec_u" side c.txt "see $ec_hit"
check "extract-check: a hit pushed from the bare root of an umbrella is refused" refused \
      "$ec_u" side

ec_reset 0
ec_stub "$ec_new"
rm -f "$root/home/.claude/tiers.conf"
new_layer "$L/notiers" "$base_url" "$base_conf"
put "$L/notiers" main b.txt "nothing to see"
check "extract-check: no installed tiers.conf refuses the push" refused "$L/notiers" main
ec_refusal "no readable tiers.conf at" "pull the agent config" \
           "extract-check: no installed tiers.conf says how to fix it"

ec_reset 1
ec_stub "$ec_new"
new_layer "$L/delete" "$base_url" "$base_conf"
put "$L/delete" topic b.txt "nothing to see"
git -C "$L/delete.git" fetch -q "$L/delete" "+refs/heads/topic:refs/heads/topic"
check "extract-check: deleting a branch goes through" pushed "$L/delete" :topic
ec_ran no "extract-check: deleting a branch runs nothing"

# The real extract-check.sh on a scratch layer-tree pair, when the machine
# has it. Each hit here is one the scrub does not flag, so a refusal
# belongs to extract-check.sh.
real_ec="$(layout_tool extract-check.sh 2>/dev/null || true)"
if [ -n "$real_ec" ] && [ -f "$real_ec" ]; then
    ec_reset 0
    real_bin="$(dirname "$ec_new")"
    mkdir -p "$real_bin"
    for f in extract-check.sh tier-audit.py tier_vocab.py; do
        cp "$(dirname "$real_ec")/$f" "$real_bin/$f"
    done
    ec_tiers "$(dirname "$real_bin")/tiers.conf"

    # real_pair DIR creates a base layer whose link check reads the
    # personal-private layer the machine file lists, which holds note-x.
    real_pair() {
        new_layer "$1" "$base_url" "name = base
order = 10
may_reference = base"
        put "$1" main MANIFEST ""
    }

    real_pair "$root/real-clean/base"
    put "$root/real-clean/base" main notes.md "nothing to see"
    check "extract-check, real: a clean base layer goes through" pushed \
          "$root/real-clean/base" main

    mail="alice""@acme.io"
    real_pair "$root/real-mail/base"
    put "$root/real-mail/base" main notes.md "write to $mail"
    check "extract-check, real: an address in the base layer is refused" refused \
          "$root/real-mail/base" main
    ec_said '^SHAPE' "extract-check, real: the refusal names the shape hit"

    real_pair "$root/real-noscan/base"
    ec_tiers "$root/noscan-tiers" noscan
    put "$root/real-noscan/base" main tiers.conf "$(cat "$root/noscan-tiers")"
    put "$root/real-noscan/base" main notes.md "write to $mail"
    check "extract-check, real: a pushed tiers.conf with no scan line is still scanned" \
          refused "$root/real-noscan/base" main
    ec_said '^SHAPE' "extract-check, real: the installed tiers.conf decides the scan"

    real_pair "$root/real-link/base"
    put "$root/real-link/base" main notes.md "see [[note-x]]"
    check "extract-check, real: a link into personal-private is refused" refused \
          "$root/real-link/base" main
    ec_said '^LINK' "extract-check, real: the refusal names the link"

    real_pair "$root/real-topic/base"
    git -C "$root/real-topic/base" branch topic main
    put "$root/real-topic/base" topic notes.md "see [[note-x]]"
    check "extract-check, real: a link in a commit not checked out is refused" refused \
          "$root/real-topic/base" topic
    ec_said '^LINK' "extract-check, real: the refusal names the link in the pushed commit"

    # The pusher's environment must not swap the tools or the layer set the
    # hook checked. An empty link checker prints no links and exits clean.
    : > "$root/empty-audit.py"
    real_pair "$root/real-env-audit/base"
    put "$root/real-env-audit/base" main notes.md "see [[note-x]]"
    TIER_AUDIT="$root/empty-audit.py" \
        check "extract-check, real: an inherited TIER_AUDIT does not turn off the link check" \
        refused "$root/real-env-audit/base" main
    ec_said '^LINK' "extract-check, real: the TIER_AUDIT refusal names the link"

    # A stand-in personal-private tree has no note-x, and tier-audit.py
    # reports no link whose target it cannot find.
    ec_other "$root/standin-private" personal-private 20 "base personal-private"
    printf '%s\n' "$P/coding-agent-recipes/main" "$root/standin-private" \
        > "$root/standin-layers"
    real_pair "$root/real-env-machine/base"
    put "$root/real-env-machine/base" main notes.md "see [[note-x]]"
    LAYOUT_MACHINE_FILE="$root/standin-layers" \
        check "extract-check, real: an inherited LAYOUT_MACHINE_FILE does not swap the layers" \
        refused "$root/real-env-machine/base" main
    ec_said '^LINK' "extract-check, real: the LAYOUT_MACHINE_FILE refusal names the link"

    # A same-layer worktree sorting after the pushed one (as main sorts
    # after compose in an umbrella) is left out of the view.
    real_umbrella() {
        real_pair "$1"
        mkdir -p "$(dirname "$1")/main"
        printf '%s\n' "name = base" "order = 10" "may_reference = base" \
            > "$(dirname "$1")/main/layer.conf"
        : > "$(dirname "$1")/main/MANIFEST"
    }

    real_umbrella "$root/real-umb-clean/compose"
    put "$root/real-umb-clean/compose" main notes.md "nothing to see"
    check "extract-check, real: a same-layer worktree beside does not fail the check" \
          pushed "$root/real-umb-clean/compose" main

    real_umbrella "$root/real-umb-link/compose"
    put "$root/real-umb-link/compose" main notes.md "see [[note-x]]"
    check "extract-check, real: a same-layer worktree beside still sees the link" \
          refused "$root/real-umb-link/compose" main
    ec_said '^LINK' "extract-check, real: the umbrella refusal names the link"
else
    echo "SKIP  extract-check, real: no extract-check.sh at ${real_ec:-the layout path}"
fi

# Hooks fail without layout-mode.sh, except post-checkout, which only
# prints and never fails.
nolm="$root/hooks-nolm"
cp -r "$here" "$nolm"
rm -f "$nolm/layout-mode.sh"
new_repo "$root/nolm"
git -C "$root/nolm" config core.hooksPath "$nolm"
put "$root/nolm" main b.txt "nothing to see"
check "hooks: a missing layout-mode.sh refuses the push" refused "$root/nolm" main
if grep -q '^hooks: cannot read layout-mode.sh beside .*, so refusing\.$' <<< "$last_out" &&
   grep -qF "hooks: restore it with git -C \"$nolm\" checkout -- layout-mode.sh" <<< "$last_out"; then
    echo "ok    hooks: a missing layout-mode.sh says how to restore it"
    pass=$((pass + 1))
else
    echo "FAIL  hooks: a missing layout-mode.sh says how to restore it, in:"
    printf '%s\n' "$last_out" | sed 's/^/      /'
    fail=$((fail + 1))
fi
if out="$(cd "$root/nolm" && HOME="$root/home" "$nolm/post-checkout" \
          0000000000000000000000000000000000000000 HEAD 1 2>&1)" &&
   grep -q '^hooks: restore it with' <<< "$out"; then
    echo "ok    hooks: post-checkout without layout-mode.sh says so and exits 0"
    pass=$((pass + 1))
else
    echo "FAIL  hooks: post-checkout without layout-mode.sh says so and exits 0:"
    printf '%s\n' "$out" | sed 's/^/      /'
    fail=$((fail + 1))
fi

echo "push-scrub-selftest: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
