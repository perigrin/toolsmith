#!/usr/bin/env bash
# toolsmith-repo sync: cloning, pulling and rebasing the tools repo from
# TOOLSMITH_REMOTE, and pushing after install. Every remote is a real bare repo.

. "$(dirname -- "$0")/lib.sh"
. "$(dirname -- "$0")/tools-repo-helpers.sh"

# sync_env: fresh env plus a bare remote seeded with bin/hello, and an
# "other machine" clone of it at $OTHER. Sets REMOTE, OTHER and REPO (the
# path the tools repo will have), and points TOOLSMITH_REMOTE at REMOTE.
sync_env() {
    new_env
    TMPDIR="$T_HOME/tmp dir"
    mkdir -p "$TMPDIR"
    REMOTE="$T_HOME/remote.git"
    OTHER="$T_HOME/other"
    t_git init -q --bare "$REMOTE"
    t_git init -q "$OTHER"
    mkdir -p "$OTHER/bin"
    write_tool "$OTHER/bin/hello" "Says hello"
    chmod +x "$OTHER/bin/hello"
    printf '%s\n' "$CATALOG_HEADER" >"$OTHER/CATALOG.md"
    t_git -C "$OTHER" add -A
    t_git -C "$OTHER" commit -q -m seed
    t_git -C "$OTHER" push -q "$REMOTE" HEAD:main
    t_git --git-dir="$REMOTE" symbolic-ref HEAD refs/heads/main
    t_git -C "$OTHER" remote add origin "$REMOTE"
    t_git -C "$OTHER" fetch -q origin
    t_git -C "$OTHER" branch -q -u origin/main 2>/dev/null || t_git -C "$OTHER" branch -q --set-upstream-to=origin/main
    REPO="$T_HOME/.local/share/toolsmith/tools"
    T_EXTRA_ENV=("TOOLSMITH_REMOTE=$REMOTE")
}

# synced_repo: canonicalise REPO, or abort the test if sync left no repo there.
# Without this guard an empty REPO turns `git -C ""` into the current
# directory, which is the toolsmith checkout itself.
synced_repo() {
    if [ ! -d "$REPO/.git" ]; then
        t_fail "tools repo exists after sync" "missing: $REPO/.git"
        exit 1
    fi
    REPO=$(t_canonical "$REPO")
}

# other_adds <name> <purpose>: commit a tool on the other machine and push it.
other_adds() {
    write_tool "$OTHER/bin/$1" "$2"
    chmod +x "$OTHER/bin/$1"
    t_git -C "$OTHER" add -A
    t_git -C "$OTHER" commit -q -m "add $1"
    t_git -C "$OTHER" push -q origin HEAD:main
}

# local_adds <name> <purpose>: commit a tool in the tools repo without pushing.
local_adds() {
    write_tool "$REPO/bin/$1" "$2"
    chmod +x "$REPO/bin/$1"
    t_git -C "$REPO" add -A
    t_git -C "$REPO" commit -q -m "add $1"
}

remote_has() {
    t_git --git-dir="$REMOTE" cat-file -e "main:bin/$1" 2>/dev/null && echo yes || echo no
}

test_sync_off_without_remote() {
    sync_env
    T_EXTRA_ENV=()
    tr_run sync
    assert_rc "sync exits 0 with no remote" 0
    assert_contains "says sync is off" "note=sync off" "$OUT"
    assert_eq "no tools repo created" no "$(exists "$REPO")"
}

test_sync_clones_missing_repo() {
    sync_env
    tr_run sync
    assert_rc "sync exits 0" 0
    synced_repo
    assert_eq "repo= is the tools repo" "$REPO" "$(kv repo)"
    assert_eq "bin/hello cloned" yes "$(exists "$REPO/bin/hello")"
    assert_contains "catalog lists hello at its local path" "- $REPO/bin/hello -- Says hello" "$(cat "$REPO/CATALOG.md")"
}

# A repo that sync cloned is recorded like one that path created, so its loss
# is refused too. Sync can still bring it back from the remote.
test_lost_clone_is_refused_and_sync_restores_it() {
    sync_env
    tr_run sync
    synced_repo
    mv "$REPO" "$T_HOME/lost"
    tr_run path
    assert_rc "path refuses to replace a lost clone" 2
    assert_contains "stderr says the repo existed before" "existed before" "$ERR"
    assert_eq "no empty repo created" no "$(exists "$REPO")"
    tr_run sync
    assert_rc "sync restores the lost clone" 0
    assert_eq "the tool is back" yes "$(exists "$REPO/bin/hello")"
    tr_run path
    assert_rc "path works again" 0
}

test_sync_pulls_new_tool() {
    sync_env
    tr_run sync
    synced_repo
    other_adds second "Is second"
    tr_run sync
    assert_rc "second sync exits 0" 0
    assert_eq "bin/second pulled" yes "$(exists "$REPO/bin/second")"
    assert_contains "catalog lists second" "- $REPO/bin/second -- Is second" "$(cat "$REPO/CATALOG.md")"
}

test_sync_rebases_local_commits() {
    sync_env
    tr_run sync
    synced_repo
    local_adds a "Is a"
    printf 'local catalog edit\n' >>"$REPO/CATALOG.md"
    t_git -C "$REPO" commit -q -am "catalog edit"
    other_adds b "Is b"
    t_git -C "$OTHER" commit -q --allow-empty -m noop
    printf 'remote catalog edit\n' >>"$OTHER/CATALOG.md"
    t_git -C "$OTHER" commit -q -am "remote catalog edit"
    t_git -C "$OTHER" push -q origin HEAD:main
    tr_run sync
    assert_rc "sync exits 0 after a catalog-only conflict" 0
    assert_eq "bin/a kept" yes "$(exists "$REPO/bin/a")"
    assert_eq "bin/b pulled" yes "$(exists "$REPO/bin/b")"
    assert_eq "history is linear" 0 "$(t_git -C "$REPO" rev-list --merges --count HEAD)"
    assert_eq "no rebase in progress" no "$(exists "$REPO/.git/rebase-merge")"
    local catalog
    catalog=$(cat "$REPO/CATALOG.md")
    assert_contains "catalog lists a" "- $REPO/bin/a -- Is a" "$catalog"
    assert_contains "catalog lists b" "- $REPO/bin/b -- Is b" "$catalog"
}

test_sync_aborts_conflicting_rebase() {
    sync_env
    tr_run sync
    synced_repo
    local_adds a "Local a"
    other_adds a "Remote a"
    local before
    before=$(t_git -C "$REPO" rev-parse HEAD)
    tr_run sync
    assert_rc "sync exits 10 on a tool conflict" 10
    assert_contains "says why" "conflict" "$OUT"
    assert_eq "HEAD unchanged" "$before" "$(t_git -C "$REPO" rev-parse HEAD)"
    assert_eq "no rebase in progress" no "$(exists "$REPO/.git/rebase-merge")"
    assert_contains "local bin/a kept" "Local a" "$(cat "$REPO/bin/a")"
}

test_sync_refuses_mismatched_origin() {
    sync_env
    tr_run sync
    synced_repo
    t_git -C "$REPO" remote set-url origin "$T_HOME/elsewhere.git"
    tr_run sync
    assert_rc "sync exits 10 when origin differs" 10
    assert_contains "says origin differs" "origin" "$OUT"
    assert_eq "origin unchanged" "$T_HOME/elsewhere.git" "$(t_git -C "$REPO" remote get-url origin)"
}

test_sync_times_out_on_hanging_remote() {
    sync_env
    T_EXTRA_ENV=("TOOLSMITH_REMOTE=ext::sleep 30" GIT_CONFIG_COUNT=1
        GIT_CONFIG_KEY_0=protocol.ext.allow GIT_CONFIG_VALUE_0=always)
    local started=$SECONDS
    tr_run sync --timeout 2
    assert_rc "sync exits 10 on a hanging remote" 10
    assert_contains "says it timed out" "timed out" "$OUT"
    assert_eq "finished within 5 seconds" yes "$( [ $((SECONDS - started)) -le 5 ] && echo yes || echo no )"
}

test_install_pushes_when_remote_set() {
    sync_env
    tr_run sync
    synced_repo
    install_new pushed "Is pushed"
    assert_rc "install exits 0" 0
    assert_eq "remote has bin/pushed" yes "$(remote_has pushed)"
}

test_install_retries_rejected_push() {
    sync_env
    tr_run sync
    synced_repo
    other_adds theirs "Is theirs"
    install_new mine "Is mine"
    assert_rc "install exits 0" 0
    assert_eq "remote has bin/theirs" yes "$(remote_has theirs)"
    assert_eq "remote has bin/mine" yes "$(remote_has mine)"
    assert_eq "bin/theirs pulled locally" yes "$(exists "$REPO/bin/theirs")"
}

test_install_keeps_commit_when_push_fails() {
    sync_env
    tr_run sync
    synced_repo
    rm -rf "$REMOTE"
    install_new kept "Is kept"
    assert_rc "install still exits 0" 0
    assert_contains "says the push failed" "push failed" "$OUT"
    assert_eq "tool committed locally" "add kept" "$(t_git -C "$REPO" log -1 --format=%s)"
}

test_install_unchanged_without_remote() {
    new_repo
    install_new plain "Is plain"
    assert_rc "install exits 0" 0
    assert_eq "no push note" "" "$(printf '%s\n' "$OUT" | grep push)"
}

run_tests
