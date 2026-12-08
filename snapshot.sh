#!/usr/bin/env bash
# Save or restore a session's workspace, so a resumed session finds its git state, its uncommitted
# and untracked work and its home folder where it left them. specs/how-this-works.md explains the
# design for users; spec §5 ("Session snapshots") has the decisions.
#
#   snapshot.sh save DIR      record the session's workspace in DIR
#   snapshot.sh restore DIR   put it back from DIR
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
#   DIR/home.tar             the session's home folder, minus the runner's own files and caches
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
#   - A snapshot over the size cap is not kept (the old one is gone too), never truncated.
#
# Environment:
#   CLACTION_SNAPSHOT_REPO     the session's checkout (required)
#   CLACTION_SNAPSHOT_HOME     the session's home folder (required)
#   CLACTION_SESSION_ID        the Claude Code session (required)
#   CLACTION_BASE_SHA          the commit every run of the session starts from (required)
#   CLACTION_SNAPSHOT_MAX_MB   size cap for a save (4096)
#   CLACTION_SNAPSHOT_EXCLUDE  paths or patterns to leave out, one per line or comma-separated
#   CLACTION_SNAPSHOT_INCLUDE  ignored paths or globs in the checkout to keep anyway (.env, local.db)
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
[[ "$mode" == save || "$mode" == restore ]] && [[ -n "$dir" ]] || die 2 "usage: snapshot.sh save|restore DIR"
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

# Save one repository (the checkout, or a submodule) into <dst>, as a delta on <base>.
save_repo() { # <repo> <dst> <base> <top: 1 for the checkout itself>
  local r="$1" dst="$2" b="$3" top="$4" e
  local gd; gd=$(g -C "$r" rev-parse --absolute-git-dir)
  mkdir -p "$dst"
  if ! g -C "$r" cat-file -e "$b^{commit}" 2>/dev/null; then log "the base commit ${b:0:10} is not in $r"; return 1; fi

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

# Put one repository back from <src>. The runner has reset it to the base commit.
restore_repo() { # <repo> <src>
  local r="$1" src="$2" k v
  local b="" head_ref="" head_sha="" index_mode="" index="" worktree=""
  while IFS='=' read -r k v; do
    case "$k" in
      base) b="$v" ;; head_ref) head_ref="$v" ;; head_sha) head_sha="$v" ;;
      index_mode) index_mode="$v" ;; index) index="$v" ;; worktree) worktree="$v" ;;
    esac
  done < "$src/meta"
  local gd; gd=$(g -C "$r" rev-parse --absolute-git-dir)

  # LFS objects first, so the checkout below finds them locally (smudge).
  untar_some "$src/lfs.tar" "$gd"
  g -C "$r" fetch -q --no-tags --no-write-fetch-head --no-recurse-submodules "$src/repo.bundle" '+refs/*:refs/claction-restore/*'

  local s ref
  while read -r s ref; do
    if g -C "$r" cat-file -e "$s" 2>/dev/null; then g -C "$r" update-ref "$ref" "$s"; else log "skipping $ref: ${s:0:10} isn't here"; fi
  done < "$src/refs.txt"
  if [[ -n "$head_ref" ]]; then
    g -C "$r" symbolic-ref HEAD "$head_ref"
  elif [[ -n "$head_sha" ]]; then
    # A HEAD saved detached is not always one the session detached. When the runner releases a
    # session it pushes the session's branch and deletes the local one (--push-outcome-on-release),
    # so the save step, which runs after it, finds HEAD detached at that branch's tip. On the
    # resume the runner fetches the branch and checks it out again. So when this checkout is on a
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

marker="$dir/$MARKER"
marker_value() { sed -n "s/^$1=//p" "$marker" | head -n1; }
size_mb() { local kb; kb=$(du -sk "$1" | cut -f1); echo $(( (kb + 1023) / 1024 )); }

case "$mode" in
save)
  [[ -d "$repo" ]] || die 2 "no checkout at $repo to save"
  mkdir -p "$home"
  # First, so that nothing short of a finished save leaves a snapshot that looks complete.
  rm -f "$marker"
  rm -rf "${dir:?}/repo" "$dir/home.tar"

  save_repo "$repo" "$dir/repo" "$base" 1
  home_ex=()
  for e in "${HOME_OWN[@]}" ${EXCLUDES[@]+"${EXCLUDES[@]}"}; do home_ex+=("--exclude=$e"); done
  tar -cf "$dir/home.tar" "${home_ex[@]}" -C "$home" .

  mb=$(size_mb "$dir")
  if (( mb > max_mb )); then
    # The old snapshot is gone too (the marker was removed above).
    rm -rf "${dir:?}/repo" "$dir/home.tar"
    die 3 "workspace is ${mb} MB, over snapshot-max-mb (${max_mb}): not saved. Leave large files out with snapshot-exclude"
  fi
  # Last. Written beside the marker and renamed, so a half-written marker can't exist either.
  {
    echo "version=$VERSION"
    echo "session=$session"
    echo "base_sha=$base"
    echo "size_mb=$mb"
    echo "saved_at=$(date +%s)"
  } > "$marker.tmp"
  mv "$marker.tmp" "$marker"
  log "saved ${mb} MB for session $session (on ${base:0:10}) in ${SECONDS}s"
  ;;

restore)
  [[ -f "$marker" ]] || die 5 "none saved for this session"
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

  restore_repo "$repo" "$dir/repo"
  mkdir -p "$home"
  tar -xf "$dir/home.tar" -C "$home"
  # Consumed: see the header. A later save writes a new marker.
  rm -f "$marker"
  log "restored session $session (saved on ${base:0:10}) in ${SECONDS}s"
  ;;
esac
