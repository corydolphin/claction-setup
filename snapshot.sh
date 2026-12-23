#!/usr/bin/env bash
# Save or restore a session's workspace, so a resumed session finds its git state, its uncommitted
# and untracked work and its home folder where it left them. specs/how-this-works.md explains the
# design for users; specs/04-inside-the-job.md has the decisions.
#
#   snapshot.sh save DIR      record the session's workspace in DIR
#   snapshot.sh restore DIR   put it back from DIR
#   snapshot.sh note-branches DIR
#                             (the runner's post-session hook, job.sh) note each repository's branches,
#                             which the runner is about to delete some of; DIR is not used
#
# Every run of a session starts from the same base commit, so a snapshot only records what the
# session changed on top of it (a git delta), never the repository itself:
#
#   DIR/repo/repo.bundle     git bundle of every new object: local commits, the index (commit I),
#                            the working tree incl. untracked files (commit W, via a temporary index),
#                            stashes, and commits an in-progress merge, rebase or cherry-pick names
#   DIR/repo/meta            the base commit, HEAD, and which commits are I and W
#   DIR/repo/refs.txt        branches, tags and remote-tracking refs, as they were
#   DIR/repo/stash.txt       the stash list, newest first
#   DIR/repo/git-state.tar   .git files outside refs: merge/rebase/cherry-pick state, info/, hooks/,
#                            and the raw index when a tree can't express it (conflicts, git add -N,
#                            skip-worktree, assume-unchanged)
#   DIR/repo/lfs.tar         Git LFS objects the base commit doesn't have
#   DIR/repo/include.tar     ignored files on the include list (CLACTION_SNAPSHOT_INCLUDE)
#   DIR/repo/empty-dirs      empty folders (git doesn't track them)
#   DIR/repo/branch-config   branch.* settings (upstreams), re-applied over the runner's .git/config
#   DIR/repo/submodules/P/   the same, for each checked-out submodule at path P
#   DIR/repos/OWNER/NAME/    the same, for each other repository of the session (the runner clones
#                            them under CLACTION_SNAPSHOT_BASE_DIR), as a delta on that repository's
#                            own base commit
#   DIR/repos.txt            which repositories are under DIR/repos
#   DIR/home.tar             the session's home folder, minus the runner's own files and caches
#                            (HOME_OWN, HOME_CACHES)
#   DIR/.claction-snapshot   the marker, written last
#
# Ignored files that aren't on the include list (node_modules, build output) are not saved: the
# job's setup steps rebuild them from the same commit on every run.
#
# Safety rules, each tested in snapshot.test.mjs:
#   - The marker is removed before a save starts and written after it finishes, so a save that was
#     cut off is never restored.
#   - A snapshot only restores into the session that saved it, onto the commit it was saved on.
#   - Restore never touches .git/config (the runner's remotes and credentials; only branch.* keys are
#     re-applied) or the runner's own files in the home folder.
#   - Restore consumes the marker: a run that dies before saving again leaves nothing older behind.
#   - Over the size cap, the git state always stays: the largest parts of the home folder are left out
#     (largest first, and the log names them) until it fits. Only when the git state alone is over the
#     cap is nothing kept (the old snapshot is gone too). A snapshot is never truncated.
#
# Environment:
#   CLACTION_SNAPSHOT_REPO     the session's checkout (required)
#   CLACTION_SNAPSHOT_HOME     the session's home folder (required)
#   CLACTION_SESSION_ID        the Claude Code session (required)
#   CLACTION_BASE_SHA          the commit every run of the session starts from (required)
#   CLACTION_SNAPSHOT_MAX_MB   size cap for a save (4096)
#   CLACTION_SNAPSHOT_EXCLUDE  paths or patterns to leave out, one per line or comma-separated
#   CLACTION_SNAPSHOT_INCLUDE  ignored paths or globs in the checkout to keep anyway (.env, local.db)
#   CLACTION_STATE_DIR         job.sh's state: its vault-files lists files in the home folder that are logins
#                              from the user's vault (vault.sh), never saved here (optional)
#   CLACTION_SNAPSHOT_BASE_DIR the runner's --base-dir: the other repositories of the session are
#                              its OWNER/NAME folders (optional)
#
# Other repositories: the runner clones them on every run at whatever their default branch is then,
# and a session can gain one at any time. Each gets a base commit of its own the first time a save
# sees it (where its HEAD forks from its origin's default branch), kept in the snapshot and in the
# clone (.git/claction-base) and reused by every later save, as the session's commit is for its own
# checkout. A restore fetches that commit from origin when the new clone lacks it, then applies the
# delta. One that can't be saved or restored is skipped with a log line: the rest still is.
#
# Exit status: 0 done; 3 over the size cap (save); 4 refused (restore: wrong session or commit,
# unreadable marker, base commit missing); 5 no snapshot (restore); 2 bad usage; 1 a failure.
set -Eeuo pipefail
trap 'rc=$?; echo "[claction] snapshot: failed (line $LINENO, exit $rc)" >&2; exit 1' ERR

MARKER=.claction-snapshot
VERSION=2

log() { echo "[claction] snapshot: $*" >&2; }
die() { log "$2"; exit "$1"; }

mode="${1:-}"
dir="${2:-}"
case "$mode" in save | restore | note-branches | _save_other | _restore_other) ;; *) mode="" ;; esac
[[ -n "$mode" && -n "$dir" ]] || die 2 "usage: snapshot.sh save|restore|note-branches DIR"
repo="${CLACTION_SNAPSHOT_REPO:-}"
home="${CLACTION_SNAPSHOT_HOME:-}"
session="${CLACTION_SESSION_ID:-}"
base="${CLACTION_BASE_SHA:-}"
max_mb="${CLACTION_SNAPSHOT_MAX_MB:-4096}"
[[ -n "$repo" && -n "$home" ]] || die 2 "CLACTION_SNAPSHOT_REPO and CLACTION_SNAPSHOT_HOME are required"
[[ -n "$session" ]] || die 2 "CLACTION_SESSION_ID is required"
# Without the base commit there is nothing for the delta to apply to.
[[ -n "$base" ]] || die 2 "CLACTION_BASE_SHA is required (the session has no base commit)"
[[ "$max_mb" =~ ^[0-9]+$ ]] || die 2 "CLACTION_SNAPSHOT_MAX_MB must be a number"
command -v git >/dev/null || die 2 "git is not installed on this runner"
mkdir -p "$dir"
dir=$(cd "$dir" && pwd)

# The runner's own files in the home folder, and caches anything can rebuild.
HOME_OWN=(./.claude ./.gitconfig ./.claction-preview ./.cache)
# Package managers' download caches: the next install fills them again. Left out of a save only (a
# snapshot that has them still restores). Yarn's global cache alone can be gigabytes (Dec 9: a
# 4.3 GB home folder over the cap lost a run's branches).
HOME_CACHES=(./.yarn/berry/cache ./.npm ./.pnpm-store ./.local/share/pnpm/store ./.bun/install/cache
  ./.cargo/registry ./.cargo/git ./go/pkg/mod ./.gradle/caches ./.m2/repository ./.nuget/packages)
# .git files that hold an in-progress operation (and info/, hooks/): saved as they are.
GIT_STATE=(MERGE_HEAD MERGE_MSG MERGE_MODE MERGE_AUTOSTASH AUTO_MERGE CHERRY_PICK_HEAD REVERT_HEAD
  ORIG_HEAD REBASE_HEAD BISECT_LOG BISECT_START BISECT_EXPECTED_REV BISECT_NAMES BISECT_TERMS
  BISECT_ANCESTORS_OK rebase-merge rebase-apply sequencer info hooks)

# patterns, excludes: how the include and exclude values are read (shared with session.sh).
# shellcheck source=patterns.sh
source "$(dirname "${BASH_SOURCE[0]}")/patterns.sh"
EXCLUDES=(); while IFS= read -r p; do EXCLUDES+=("$p"); done < <(patterns "${CLACTION_SNAPSHOT_EXCLUDE:-}")
INCLUDES=(); while IFS= read -r p; do INCLUDES+=("$p"); done < <(patterns "${CLACTION_SNAPSHOT_INCLUDE:-}")

# git, never running the session's hooks or a background gc mid-snapshot, and never taking the
# optional locks (`git status` would otherwise refresh and rewrite the session's index).
g() { GIT_OPTIONAL_LOCKS=0 git -c core.hooksPath=/dev/null -c gc.auto=0 -c maintenance.auto=false "$@"; }
# commit-tree needs an identity; the runner's git config may have none.
ident() { GIT_AUTHOR_NAME=claction GIT_AUTHOR_EMAIL=snapshot@claction.invalid GIT_COMMITTER_NAME=claction GIT_COMMITTER_EMAIL=snapshot@claction.invalid "$@"; }
has_lfs() { git lfs version >/dev/null 2>&1; }
# tar the named entries of a folder; an empty file when there are none (GNU tar won't make an empty archive).
tar_some() { # <out> <folder> [entries...]
  local out="$1" from="$2"; shift 2
  if [[ $# -gt 0 ]]; then tar -cf "$out" -C "$from" "$@"; else : > "$out"; fi
}
untar_some() { # <archive> <folder>
  if [[ -s "$1" ]]; then tar -xf "$1" -C "$2"; fi
}
drop_refs() { # <repo> <prefix>
  local ref
  while read -r ref; do g -C "$1" update-ref -d "$ref"; done < <(g -C "$1" for-each-ref --format='%(refname)' "$2")
}

# When the runner releases a session it detaches HEAD and deletes the session's branch in each
# repository (Claude Code 2.1.332), after its post-session hook and before the save step. It pushes the
# branch first only if the job has credentials for that, which ours has not, so commits only on that
# branch would be lost. note_branches runs in the hook; put_back_branches undoes the deletion.
BRANCH_NOTE=claction-branches
note_branches() { # <repo>
  local r="$1" gd; gd=$(g -C "$r" rev-parse --absolute-git-dir)
  {
    printf 'head %s\n' "$(g -C "$r" symbolic-ref -q HEAD || true)"
    g -C "$r" for-each-ref --format='branch %(objectname) %(refname)' refs/heads/
    g -C "$r" config --local --get-regexp '^branch\.' | sed 's/^/config /' || true
  } > "$gd/$BRANCH_NOTE.tmp"
  mv "$gd/$BRANCH_NOTE.tmp" "$gd/$BRANCH_NOTE"
}
# The session could have written the note: it only ever adds branches that are missing, at commits that
# are here, with their branch.* settings.
put_back_branches() { # <repo>
  local r="$1" gd kind a b on="" n=0 back=$'\n'
  gd=$(g -C "$r" rev-parse --absolute-git-dir)
  [[ -f "$gd/$BRANCH_NOTE" ]] || return 0
  while read -r kind a b; do
    case "$kind" in
      head) on="$a" ;;
      branch)
        [[ "$b" == refs/heads/* && "$a" =~ ^[0-9a-f]{40,64}$ ]] && g check-ref-format "$b" || continue
        if g -C "$r" rev-parse -q --verify "$b" >/dev/null || ! g -C "$r" cat-file -e "$a^{commit}" 2>/dev/null; then continue; fi
        g -C "$r" update-ref "$b" "$a" || continue
        back+="${b#refs/heads/}"$'\n'
        n=$((n + 1))
        ;;
      config)
        # Only a branch put back above: git deletes a branch's settings with it.
        [[ "$a" =~ ^branch\.(.+)\.[^.]+$ && "$back" == *$'\n'"${BASH_REMATCH[1]}"$'\n'* ]] || continue
        g -C "$r" config --local --replace-all "$a" "$b" || true
        ;;
    esac
  done < "$gd/$BRANCH_NOTE"
  rm -f "$gd/$BRANCH_NOTE"
  # HEAD was on a branch, and is now detached at that branch's commit: the runner did that.
  if [[ "$on" == refs/heads/* ]] && ! g -C "$r" symbolic-ref -q HEAD >/dev/null &&
    [[ "$(g -C "$r" rev-parse -q --verify "$on" || true)" == "$(g -C "$r" rev-parse -q --verify HEAD || true)" ]]; then
    g -C "$r" symbolic-ref HEAD "$on"
  fi
  if (( n > 0 )); then log "put back $n branch(es) the runner deleted in $r when it released the session"; fi
}

# Save one repository (the checkout, a submodule, or another repository) into <dst>, as a delta on
# <base>; with no base (another repository), as a delta on what its remote-tracking refs hold.
save_repo() { # <repo> <dst> <base> <top: 1 for the checkout itself>
  local r="$1" dst="$2" b="$3" top="$4" e
  local gd; gd=$(g -C "$r" rev-parse --absolute-git-dir)
  mkdir -p "$dst"
  if ! g -C "$r" cat-file -e "$b^{commit}" 2>/dev/null; then log "the base commit ${b:0:10} is not in $r"; return 1; fi
  put_back_branches "$r"

  local head_ref head_sha
  head_ref=$(g -C "$r" symbolic-ref -q HEAD || true)
  head_sha=$(g -C "$r" rev-parse -q --verify HEAD || true)
  local parent=(); if [[ -n "$head_sha" ]]; then parent=(-p "$head_sha"); fi

  # The index: a tree (commit I) when one can express it; otherwise the raw index file is kept, and
  # commit I carries every blob it names. A tree can't hold conflicts, `git add -N` entries, or
  # skip-worktree and assume-unchanged flags.
  # Everything below reads a copy of the index: write-tree and status would update the real one.
  local tmp_index="$dst/.index.tmp" index_copy="$dst/.index.copy"
  if [[ -f "$gd/index" ]]; then cp "$gd/index" "$index_copy"; else rm -f "$index_copy"; fi
  local index_mode=tree idx tree="" unmerged flags
  unmerged=$(GIT_INDEX_FILE="$index_copy" g -C "$r" ls-files -u)
  flags=$( { GIT_INDEX_FILE="$index_copy" g -C "$r" ls-files -t | grep '^S ' || true
    GIT_INDEX_FILE="$index_copy" g -C "$r" ls-files -v | grep '^[a-z] ' || true
    GIT_INDEX_FILE="$index_copy" g -C "$r" status --porcelain=v2 --untracked-files=no | grep '^1 \.A ' || true; } )
  if [[ -z "$unmerged" && -z "$flags" ]]; then tree=$(GIT_INDEX_FILE="$index_copy" g -C "$r" write-tree 2>/dev/null || true); fi
  if [[ -n "$tree" ]]; then
    idx=$(ident g -C "$r" commit-tree "$tree" ${parent[@]+"${parent[@]}"} -m "claction snapshot: index")
  else
    index_mode=raw
    tree=$(GIT_INDEX_FILE="$index_copy" g -C "$r" ls-files -s | awk '$1 != "160000" { print $2 }' | sort -u | awk '{ printf "100644 blob %s\t%s\n", $1, $1 }' | g -C "$r" mktree)
    idx=$(ident g -C "$r" commit-tree "$tree" ${parent[@]+"${parent[@]}"} -m "claction snapshot: index blobs")
  fi

  # The working tree, untracked files included and ignored ones not: `git add -A` into a copy of
  # the index (the real one is never touched). LFS files go through the clean filter as usual.
  local wt
  if [[ -f "$index_copy" ]]; then cp "$index_copy" "$tmp_index"; else rm -f "$tmp_index"; fi
  local spec=(.)
  for e in ${EXCLUDES[@]+"${EXCLUDES[@]}"}; do spec+=(":(exclude)$e" ":(exclude)*/$e"); done
  GIT_INDEX_FILE="$tmp_index" g -C "$r" add -A -- "${spec[@]}" 2>/dev/null
  tree=$(GIT_INDEX_FILE="$tmp_index" g -C "$r" write-tree)
  wt=$(ident g -C "$r" commit-tree "$tree" -p "$idx" -m "claction snapshot: working tree")
  rm -f "$tmp_index" "$index_copy"

  # Refs to carry: I and W, stashes, and every commit or tree an in-progress operation names (full
  # hashes anywhere in its files, abbreviated ones in rebase and cherry-pick todo lists).
  g -C "$r" update-ref refs/claction/worktree "$wt"
  g -C "$r" for-each-ref --format='%(objectname) %(refname) %(symref)' |
    awk '$3 == "" && $2 !~ /^refs\/claction\// && $2 != "refs/stash" { print $1, $2 }' > "$dst/refs.txt"
  g -C "$r" log -g --format='%H%x09%gs' refs/stash > "$dst/stash.txt" 2>/dev/null || : > "$dst/stash.txt"
  local state_files=() sha type n=0
  for e in "${GIT_STATE[@]}"; do
    if [[ -e "$gd/$e" && "$e" != info && "$e" != hooks ]]; then state_files+=("$gd/$e"); fi
  done
  while read -r sha; do
    type=$(g -C "$r" cat-file -t "$sha" 2>/dev/null || true)
    case "$type" in
      commit | tag) g -C "$r" update-ref "refs/claction/keep/$n" "$(g -C "$r" rev-parse "$sha")"; n=$((n + 1)) ;;
      tree) g -C "$r" update-ref "refs/claction/keep/$n" "$(ident g -C "$r" commit-tree "$sha" -m "claction snapshot: tree")"; n=$((n + 1)) ;;
    esac
  done < <( { cut -f1 "$dst/stash.txt"
    if [[ ${#state_files[@]} -gt 0 ]]; then grep -rhoE '\b[0-9a-f]{7,40}\b' "${state_files[@]}" || true; fi; } | sort -u)

  # Only the objects the base commit doesn't have. Refs at the base commit itself are left out
  # of the bundle; refs.txt puts them back.
  local bundle_refs=()
  while IFS= read -r e; do bundle_refs+=("$e"); done < <(
    { cut -d' ' -f2 "$dst/refs.txt"; g -C "$r" for-each-ref --format='%(refname)' refs/claction/; } | sort -u)
  if ! g -C "$r" bundle create -q "$dst/repo.bundle" "${bundle_refs[@]}" --not "$b" 2>"$dst/.bundle.err"; then
    log "git bundle failed in $r: $(cat "$dst/.bundle.err")"
    drop_refs "$r" refs/claction/
    return 1
  fi
  rm -f "$dst/.bundle.err"
  drop_refs "$r" refs/claction/

  # .git files outside refs, and the raw index when the index needed it.
  local state=()
  for e in "${GIT_STATE[@]}"; do if [[ -e "$gd/$e" ]]; then state+=("$e"); fi; done
  if [[ "$index_mode" == raw ]]; then
    state+=(index)
    for e in "$gd"/sharedindex.*; do if [[ -e "$e" ]]; then state+=("$(basename "$e")"); fi; done
  fi
  tar_some "$dst/git-state.tar" "$gd" ${state[@]+"${state[@]}"}

  # Git LFS objects the base commit doesn't have (new or changed LFS files, in any saved ref).
  local objs=()
  if [[ -d "$gd/lfs/objects" ]]; then
    local have=""
    if has_lfs; then have=$(g -C "$r" lfs ls-files -l "$b" 2>/dev/null | awk '{ print $1 }' || true); fi
    while IFS= read -r e; do
      if ! grep -qx "$(basename "$e")" <<<"$have"; then objs+=("$e"); fi
    done < <(cd "$gd" && find lfs/objects -type f)
  fi
  tar_some "$dst/lfs.tar" "$gd" ${objs[@]+"${objs[@]}"}

  # Empty folders, outside .git and not ignored.
  (cd "$r" && find . -name .git -prune -o -type d -empty -print | sed -e 's|^\./||' -e '/^\.$/d' |
    g check-ignore --stdin -v -n | awk -F'\t' '$1 == "::" { print $2 }') > "$dst/empty-dirs" || true

  # Upstream tracking and other branch settings: the rest of .git/config is the runner's.
  g -C "$r" config --local --get-regexp '^branch\.' > "$dst/branch-config" 2>/dev/null || : > "$dst/branch-config"

  # Ignored files on the include list (the checkout only).
  local inc=() p f
  if [[ "$top" == 1 ]]; then
    for p in ${INCLUDES[@]+"${INCLUDES[@]}"}; do
      while IFS= read -r f; do
        if [[ -n "$f" && -e "$r/$f" ]]; then inc+=("$f"); fi
      done < <(cd "$r" && bash -c 'shopt -s nullglob dotglob; shopt -s globstar 2>/dev/null; for f in '"$p"'; do printf "%s\n" "$f"; done')
    done
  fi
  # Files the session added (claction-session include): its list, ~/.claction/include. The session
  # wrote that list and this step has the job's privileges, so nothing in it is evaluated: each line
  # is one literal path, and must be inside the checkout, not .git, git-ignored (the rest is saved above)
  # and not excluded by the repository (snapshot-exclude always wins). Anything else is skipped.
  if [[ "$top" == 1 && -f "$home/.claction/include" ]]; then
    local rtop kdir
    rtop=$(cd "$r" && pwd -P)
    while IFS= read -r f || [[ -n "$f" ]]; do
      case "$f" in "" | /* | .. | ../* | */.. | */../* | .git | .git/*) continue ;; esac
      [[ -e "$r/$f" || -L "$r/$f" ]] || continue
      kdir=$(cd "$r/$(dirname "$f")" 2>/dev/null && pwd -P) || continue
      case "$kdir/" in "$rtop"/*) ;; *) continue ;; esac
      if excludes "${CLACTION_SNAPSHOT_EXCLUDE:-}" "$f"; then continue; fi
      g -C "$r" check-ignore -q -- "$f" 2>/dev/null || continue
      inc+=("./$f") # ./ so a name that starts with - is not an option
    done < "$home/.claction/include"
  fi
  tar_some "$dst/include.tar" "$r" ${inc[@]+"${inc[@]}"}

  printf 'base=%s\nhead_ref=%s\nhead_sha=%s\nindex_mode=%s\nindex=%s\nworktree=%s\n' \
    "$b" "$head_ref" "$head_sha" "$index_mode" "$idx" "$wt" > "$dst/meta"

  # Checked-out submodules: the same, each a delta on the commit the base commit records for it.
  local m sub_base path
  : > "$dst/submodules.txt"
  while read -r m _ _ path; do
    if [[ "$m" != 160000 || ! -e "$r/$path/.git" ]]; then continue; fi
    sub_base=$(g -C "$r" ls-tree "$b" -- "$path" | awk '{ print $3 }')
    if [[ -z "$sub_base" ]]; then log "submodule $path is new since the base commit: its work is not saved"; continue; fi
    save_repo "$r/$path" "$dst/submodules/$path" "$sub_base" 0
    printf '%s\n' "$path" >> "$dst/submodules.txt"
  done < <(g -C "$r" ls-files -s)
}

# Remove the base commit's files that the runner's checkout of the session's branch left behind.
# The job checks out the base commit; the runner then moves the checkout to the session's branch
# without deleting files it no longer tracks (so the job's build output stays), and a restore's
# read-tree only removes files the index it starts from tracks. So a file deleted on the branch
# (the session merged main, which deleted it) is left as an untracked copy of the base commit's
# version, and comes back after every pause. Only a file that is exactly that is removed: tracked in
# the base commit, tracked by nothing now (index, and the saved working tree when given), not
# ignored, and with the base commit's content.
tidy_base() { # <repo> <base> [saved working tree]
  local r="$1" b="$2" keep="${3:-}" f want have n=0
  local index_files keep_files
  index_files=$(g -C "$r" ls-files -z | tr '\0' '\n')
  keep_files=""
  if [[ -n "$keep" ]]; then keep_files=$(g -C "$r" ls-tree -r -z --name-only "$keep^{tree}" | tr '\0' '\n'); fi
  while IFS= read -r f; do
    [[ -n "$f" && -f "$r/$f" && ! -L "$r/$f" ]] || continue
    if grep -qxF -- "$f" <<<"$index_files"; then continue; fi
    if [[ -n "$keep_files" ]] && grep -qxF -- "$f" <<<"$keep_files"; then continue; fi
    want=$(g -C "$r" rev-parse -q --verify "$b:$f" 2>/dev/null || true)
    have=$(g -C "$r" hash-object -- "$f" 2>/dev/null || true)
    [[ -n "$want" && "$want" == "$have" ]] || continue
    rm -f -- "$r/$f"
    rmdir -p -- "$(dirname "$r/$f")" 2>/dev/null || true
    n=$((n + 1))
  done < <(g -C "$r" ls-files -z --others --exclude-standard | tr '\0' '\n')
  if (( n > 0 )); then log "removed $n file(s) the base commit has but the session's branch deleted (left behind by the checkout)"; fi
  return 0
}

# Put one repository back from <src>. The runner has reset it to the base commit.
restore_repo() { # <repo> <src> [other: 1 for another repository]
  local r="$1" src="$2" other="${3:-0}" k v
  local b="" head_ref="" head_sha="" index_mode="" index="" worktree=""
  while IFS='=' read -r k v; do
    case "$k" in
      base) b="$v" ;; head_ref) head_ref="$v" ;; head_sha) head_sha="$v" ;;
      index_mode) index_mode="$v" ;; index) index="$v" ;; worktree) worktree="$v" ;;
    esac
  done < "$src/meta"
  local gd; gd=$(g -C "$r" rev-parse --absolute-git-dir)

  local s ref
  # LFS objects first, so the checkout below finds them locally (smudge).
  untar_some "$src/lfs.tar" "$gd"
  g -C "$r" fetch -q --no-tags --no-write-fetch-head --no-recurse-submodules "$src/repo.bundle" '+refs/*:refs/claction-restore/*'

  while read -r s ref; do
    # Another repository's remote-tracking refs: the fresh clone's are newer than the saved ones.
    if [[ "$other" == 1 && "$ref" == refs/remotes/* ]] && g -C "$r" rev-parse -q --verify "$ref" >/dev/null; then continue; fi
    if g -C "$r" cat-file -e "$s" 2>/dev/null; then g -C "$r" update-ref "$ref" "$s"; else log "skipping $ref: ${s:0:10} isn't here"; fi
  done < "$src/refs.txt"
  if [[ -n "$head_ref" ]]; then
    g -C "$r" symbolic-ref HEAD "$head_ref"
  elif [[ -n "$head_sha" ]]; then
    # A HEAD saved detached is not always one the session detached: without a note of the branches (a
    # snapshot from before v3.2.2, or a hook that did not run) the save found it as the runner left it.
    # If the branch had been pushed, the runner has checked it out again. So when this checkout is on a
    # branch at the very commit HEAD was saved at, the session was on that branch: leave it there.
    local on
    on=$(g -C "$r" symbolic-ref -q HEAD || true)
    if [[ -z "$on" || "$(g -C "$r" rev-parse -q --verify "$on" || true)" != "$head_sha" ]]; then
      g -C "$r" update-ref --no-deref HEAD "$head_sha"
    fi
  fi

  # Files as the session left them, then the index as it was (staged vs. unstaged, conflicts, flags).
  g -C "$r" read-tree --reset -u "$worktree^{tree}"
  if [[ "$index_mode" == tree ]]; then g -C "$r" read-tree "$index^{tree}"; fi
  untar_some "$src/git-state.tar" "$gd" # the raw index, merge/rebase state, info/, hooks/
  g -C "$r" update-index -q --refresh >/dev/null 2>&1 || true
  if [[ "$other" != 1 ]]; then tidy_base "$r" "$b" "$worktree"; fi

  # Stashes, oldest first, with their messages.
  if [[ -s "$src/stash.txt" ]]; then
    g -C "$r" update-ref -d refs/stash 2>/dev/null || true
    local msg
    while IFS=$'\t' read -r s msg; do
      g -C "$r" update-ref --create-reflog -m "$msg" refs/stash "$s"
    done < <(sed '1!G;h;$!d' "$src/stash.txt")
  fi
  while read -r k v; do
    if [[ -n "$k" ]]; then g -C "$r" config --local --replace-all "$k" "$v"; fi
  done < "$src/branch-config"
  while IFS= read -r k; do if [[ -n "$k" ]]; then mkdir -p "$r/$k"; fi; done < "$src/empty-dirs"
  untar_some "$src/include.tar" "$r"
  drop_refs "$r" refs/claction-restore/

  local path
  while IFS= read -r path; do
    if [[ -z "$path" ]]; then continue; fi
    if [[ ! -e "$r/$path/.git" ]]; then
      log "submodule $path isn't checked out on this runner (checkout with submodules: true): its saved work is not restored"
    elif ! g -C "$r/$path" cat-file -e "$(sed -n 's/^base=//p' "$src/submodules/$path/meta")^{commit}" 2>/dev/null; then
      log "submodule $path isn't at the commit it was saved on: its saved work is not restored"
    else
      restore_repo "$r/$path" "$src/submodules/$path"
    fi
  done < "$src/submodules.txt"
}

# The restore allow-lists (specs/06-security-model.md, "The session key"): checked for the whole
# snapshot, submodules included, before anything is restored, so a refusal leaves nothing half done.
tar_check() { node "$(dirname "${BASH_SOURCE[0]}")/tar-check.mjs" "$@"; }
check_repo() { # <src>
  local src="$1" path k v
  local only; only="$(IFS=,; echo "${GIT_STATE[*]}"),index,sharedindex.*"
  tar_check "$src/git-state.tar" --only "$only" --no-symlinks || return 4
  tar_check "$src/lfs.tar" --only lfs --no-symlinks || return 4
  if [[ -e "$src/include.tar" ]]; then tar_check "$src/include.tar" --no-dot-git || return 4; fi
  while read -r k v; do
    if [[ -n "$k" && ! "$k" =~ ^branch\.[^[:space:]]+$ ]]; then log "refused: $k is not a branch setting"; return 4; fi
  done < "$src/branch-config"
  while IFS= read -r k; do
    if ! safe_relpath "$k"; then log "refused: empty folder "$k" is outside the checkout"; return 4; fi
  done < "$src/empty-dirs"
  while IFS= read -r path; do
    if [[ -z "$path" ]]; then continue; fi
    if ! safe_relpath "$path"; then log "refused: submodule "$path" is outside the checkout"; return 4; fi
    if [[ -d "$src/submodules/$path" ]]; then check_repo "$src/submodules/$path" || return 4; fi
  done < "$src/submodules.txt"
}
# A path inside a folder: not absolute, no `..`, never into .git.
safe_relpath() {
  [[ -z "$1" ]] && return 0
  [[ "$1" != /* && "/$1/" != */../* && "/$1/" != */.git/* ]]
}

# Other repositories (see the header): OWNER/NAME, and where each is on this runner.
base_dir="${CLACTION_SNAPSHOT_BASE_DIR:-}"
other_name_ok() { # <OWNER/NAME>: two plain path segments, neither . nor ..
  local o="${1%%/*}" n="${1#*/}"
  [[ "$1" == */* && "$n" != */* && "$o" =~ ^[A-Za-z0-9_.-]+$ && "$n" =~ ^[A-Za-z0-9_.-]+$ ]] || return 1
  [[ "$o" != . && "$o" != .. && "$n" != . && "$n" != .. ]]
}
# Each other repository with a checkout here, as OWNER/NAME<tab>folder. Never the session's own checkout.
other_repos() {
  local top name d seen=""
  top=$(cd "$repo" 2>/dev/null && pwd -P) || top=""
  {
    if [[ -n "$base_dir" && -d "$base_dir" ]]; then
      for d in "$base_dir"/*/*/; do
        if [[ -e "$d.git" ]]; then d="${d%/}"; printf '%s\n' "${d#"$base_dir"/}"; fi
      done
    fi
  } | while IFS= read -r name; do
    other_name_ok "$name" || continue
    case "$name" in _*) continue ;; esac # the runner's own folders (_sessions)
    case $'\n'"$seen"$'\n' in *$'\n'"$name"$'\n'*) continue ;; esac
    seen+="$name"$'\n'
    d="$base_dir/$name"
    [[ -e "$d/.git" ]] || continue
    if [[ "$(cd "$d" && pwd -P)" == "$top" ]]; then continue; fi
    printf '%s\t%s\n' "$name" "$d"
  done
}

marker="$dir/$MARKER"
marker_value() { sed -n "s/^$1=//p" "$marker" | head -n1; }
size_mb() { local kb; kb=$(du -sk "$1" | cut -f1); echo $(( (kb + 1023) / 1024 )); }
# The home folder archive's parts, largest first, as bytes<tab>part (bytes as stored in the archive): a part is a top-level entry, or
# one level deeper in a top-level folder that starts with a dot (.yarn/berry, .local/share), where
# the large things are. <home.tar> <how many; 0: all>
home_largest() {
  tar -tvf "$1" | awk '
    $1 !~ /^d/ {
      p = $6; for (i = 7; i <= NF; i++) p = p " " $i
      n = split(p, s, "/")
      key = s[1] "/" s[2] # ./name: a file at the top, or what a folder holds
      if (s[2] ~ /^\./ && n > 3) key = key "/" s[3]
      t[key] += int(($3 + 511) / 512) * 512 + 512 # as tar stores it: a header, then 512-byte blocks
    }
    END { for (k in t) printf "%d\t%s\n", t[k], k }' | sort -t$'\t' -k1,1nr | { if [[ "$2" -gt 0 ]]; then head -n "$2"; else cat; fi; }
}

case "$mode" in
note-branches)
  if [[ -e "$repo/.git" ]]; then note_branches "$repo"; fi
  while IFS=$'\t' read -r name folder; do
    # A subshell, so one broken clone doesn't stop the rest.
    (note_branches "$folder") || log "could not note the branches of $name"
  done < <(other_repos)
  ;;

save)
  [[ -d "$repo" ]] || die 2 "no checkout at $repo to save"
  mkdir -p "$home"
  # First, so that nothing short of a finished save leaves a snapshot that looks complete.
  rm -f "$marker"
  rm -rf "${dir:?}/repo" "$dir/repos" "$dir/repos.txt" "$dir/home.tar"

  save_repo "$repo" "$dir/repo" "$base" 1
  # Each in its own process: one that fails is left out, and the rest of the save goes on.
  : > "$dir/repos.txt"
  while IFS=$'\t' read -r name folder; do
    if bash "${BASH_SOURCE[0]}" _save_other "$dir" "$name" "$folder"; then
      printf '%s\n' "$name" >> "$dir/repos.txt"
      log "saved $name too ($folder)"
    else
      rm -rf "${dir:?}/repos/$name"
      log "could not save $name ($folder): its unpushed work is not in this snapshot"
    fi
  done < <(other_repos)
  home_ex=()
  for e in "${HOME_OWN[@]}" "${HOME_CACHES[@]}" ${EXCLUDES[@]+"${EXCLUDES[@]}"}; do home_ex+=("--exclude=$e"); done
  # A login in use when the runner stopped: the vault has it, and a copy here would soon be a stale one.
  if [[ -f "${CLACTION_STATE_DIR:-}/vault-files" ]]; then
    while IFS= read -r e; do if [[ -n "$e" ]]; then home_ex+=("--exclude=./$e"); fi; done < "$CLACTION_STATE_DIR/vault-files"
  fi
  tar -cf "$dir/home.tar" "${home_ex[@]}" -C "$home" .

  # What each part weighs, so a big snapshot says where its size is.
  git_mb=$(size_mb "$dir/repo")
  sizes="checkout ${git_mb} MB"
  while IFS= read -r name; do
    if [[ -n "$name" ]]; then o_mb=$(size_mb "$dir/repos/$name"); git_mb=$((git_mb + o_mb)); sizes+=", $name ${o_mb} MB"; fi
  done < "$dir/repos.txt"
  home_mb=$(size_mb "$dir/home.tar")
  sizes+=", home folder ${home_mb} MB"
  if (( home_mb >= 256 )); then sizes+=" (largest: $(home_largest "$dir/home.tar" 5 | awk -F'\t' '{ printf "%s%s %d MB", (NR > 1 ? ", " : ""), $2, ($1 + 1048575) / 1048576 }'))"; fi
  log "sizes: $sizes"

  mb=$(size_mb "$dir")
  dropped=""
  if (( mb > max_mb )); then
    if (( git_mb >= max_mb )); then
      # The git state alone is over the cap: nothing is kept, and the old snapshot is gone too (the
      # marker was removed above).
      rm -rf "${dir:?}/repo" "$dir/repos" "$dir/repos.txt" "$dir/home.tar"
      die 3 "workspace is ${mb} MB, over snapshot-max-mb (${max_mb}), and its git state alone is ${git_mb} MB: not saved. Leave large untracked files out with snapshot-exclude"
    fi
    # Keep the git state (branches, commits, edits: what can't be rebuilt), and leave the home
    # folder's largest parts out, largest first, until the rest fits.
    room=$(( (max_mb - git_mb) * 1048576 ))
    total=$(home_largest "$dir/home.tar" 0 | awk -F'\t' '{ t += $1 } END { print t + 0 }')
    drop_ex=()
    while IFS=$'\t' read -r bytes part; do
      (( total + 65536 > room )) || break # the folders' headers and the archive's end
      drop_ex+=("--exclude=$part")
      dropped+="${dropped:+, }${part#./} $(( (bytes + 1048575) / 1048576 )) MB"
      total=$((total - bytes))
    done < <(home_largest "$dir/home.tar" 0)
    tar -cf "$dir/home.tar" "${home_ex[@]}" ${drop_ex[@]+"${drop_ex[@]}"} -C "$home" .
    mb=$(size_mb "$dir")
    if (( mb > max_mb )); then
      rm -rf "${dir:?}/repo" "$dir/repos" "$dir/repos.txt" "$dir/home.tar"
      die 3 "workspace is ${mb} MB, over snapshot-max-mb (${max_mb}) even without its home folder's largest parts: not saved. Leave large files out with snapshot-exclude"
    fi
    log "over snapshot-max-mb (${max_mb}): saved the git state, and left these out of the home folder: $dropped"
  fi
  # Last. Written beside the marker and renamed, so a half-written marker can't exist either.
  {
    echo "version=$VERSION"
    echo "session=$session"
    echo "base_sha=$base"
    echo "size_mb=$mb"
    echo "max_mb=$max_mb"
    echo "home_dropped=$dropped"
    echo "saved_at=$(date +%s)"
  } > "$marker.tmp"
  mv "$marker.tmp" "$marker"
  log "saved ${mb} MB for session $session (on ${base:0:10}) in ${SECONDS}s"
  ;;

_save_other) # <dir> <OWNER/NAME> <folder>
  r="$4"
  gd=$(g -C "$r" rev-parse --absolute-git-dir)
  # Its base commit: the one this session pinned for it (a restore leaves it in the clone), else where
  # its HEAD forks from its origin's default branch. It must be a commit this clone has.
  b=$(head -c 64 "$gd/claction-base" 2>/dev/null | tr -cd '0-9a-f' || true)
  if [[ -z "$b" ]] || ! g -C "$r" cat-file -e "$b^{commit}" 2>/dev/null; then
    b=""
    up=$(g -C "$r" rev-parse -q --verify refs/remotes/origin/HEAD || g -C "$r" for-each-ref --count=1 --format='%(objectname)' refs/remotes/ || true)
    head_sha=$(g -C "$r" rev-parse -q --verify HEAD || true)
    if [[ -n "$up" && -n "$head_sha" ]]; then b=$(g -C "$r" merge-base "$head_sha" "$up" || true); fi
    [[ -n "$b" ]] || b="$up"
  fi
  [[ -n "$b" ]] || die 1 "$3 has no commit from its origin to save it on"
  save_repo "$r" "$dir/repos/$3" "$b" 0
  printf '%s\n' "$b" > "$gd/claction-base"
  ;;

_restore_other) # <dir> <OWNER/NAME> <folder>
  r="$4"
  b=$(sed -n 's/^base=//p' "$dir/repos/$3/meta" | head -n1)
  [[ "$b" =~ ^[0-9a-f]{40,64}$ ]] || die 4 "refused: $3 has no base commit"
  if ! g -C "$r" cat-file -e "$b^{commit}" 2>/dev/null; then
    # The runner cloned a newer commit, or shallow: get the one this session's work is on.
    depth=(); if [[ "$(g -C "$r" rev-parse --is-shallow-repository)" == true ]]; then depth=(--depth=1); fi
    g -C "$r" fetch -q --no-tags --no-write-fetch-head --no-recurse-submodules ${depth[@]+"${depth[@]}"} origin "$b"
  fi
  restore_repo "$r" "$dir/repos/$3" 1
  printf '%s\n' "$b" > "$(g -C "$r" rev-parse --absolute-git-dir)/claction-base"
  ;;

restore)
  if [[ ! -f "$marker" ]]; then
    if [[ -e "$repo/.git" ]] && g -C "$repo" cat-file -e "$base^{commit}" 2>/dev/null; then tidy_base "$repo" "$base"; fi
    die 5 "none saved for this session"
  fi
  [[ "$(marker_value version)" == "$VERSION" ]] || die 4 "refused: unreadable snapshot (version $(marker_value version))"
  [[ "$(marker_value session)" == "$session" ]] || die 4 "refused: this snapshot belongs to another session"
  [[ "$(marker_value base_sha)" == "$base" ]] ||
    die 4 "refused: the snapshot was taken on $(marker_value base_sha | cut -c1-10), this session now starts from ${base:0:10}"
  [[ -f "$dir/repo/meta" && -f "$dir/home.tar" ]] || die 4 "refused: snapshot files are missing"
  [[ -e "$repo/.git" ]] || die 1 "no checkout at $repo to restore into"
  g -C "$repo" cat-file -e "$base^{commit}" 2>/dev/null || die 4 "refused: the base commit ${base:0:10} is not in this checkout"
  check_repo "$dir/repo" || die 4 "refused: the snapshot holds something restore never writes"
  never=$(IFS=,; echo "${HOME_OWN[*]}")
  tar_check "$dir/home.tar" --never "$never" || die 4 "refused: the snapshot holds something restore never writes"
  others=()
  if [[ -f "$dir/repos.txt" ]]; then
    while IFS= read -r name; do
      [[ -n "$name" ]] || continue
      other_name_ok "$name" || die 4 "refused: \"$name\" is not a repository name"
      [[ -f "$dir/repos/$name/meta" ]] || die 4 "refused: snapshot files for $name are missing"
      check_repo "$dir/repos/$name" || die 4 "refused: the snapshot holds something restore never writes"
      grep -qE '^base=[0-9a-f]{40,64}$' "$dir/repos/$name/meta" || die 4 "refused: $name has no base commit"
      others+=("$name")
    done < "$dir/repos.txt"
  fi

  restore_repo "$repo" "$dir/repo"
  # Each in its own process: one that can't be restored (not on this runner, or its origin doesn't
  # have the commits its work builds on) is skipped, and the session starts anyway.
  for name in ${others[@]+"${others[@]}"}; do
    folder="$base_dir/$name"
    if [[ -z "$base_dir" || ! -e "$folder/.git" ]]; then
      log "$name isn't checked out on this runner: its saved work is not restored"
    elif bash "${BASH_SOURCE[0]}" _restore_other "$dir" "$name" "$folder"; then
      log "restored $name too ($folder)"
    else
      log "could not restore $name ($folder): it is as the runner checked it out"
    fi
  done
  mkdir -p "$home"
  tar -xf "$dir/home.tar" -C "$home"
  dropped=$(marker_value home_dropped)
  if [[ -n "$dropped" ]]; then log "this snapshot was over the size cap when saved, so these were left out of the home folder: $dropped"; fi
  # Consumed: see the header. A later save writes a new marker.
  rm -f "$marker"
  log "restored session $session (saved on ${base:0:10}) in ${SECONDS}s"
  ;;
esac
