#!/bin/bash
# Oulala session-transcript archiver
# ----------------------------------
# Preserves EVERY Claude Code session transcript for the live Oulala project so
# no context is ever lost — even when a session crashes. Claude writes each
# session to ~/.claude/projects/<proj>/<uuid>.jsonl; this mirrors them (gzipped)
# into a dedicated private git repo and pushes.
#
# Crash-safe BY DESIGN: it's wired to the SessionStart hook, so the NEXT session
# to boot sweeps up the PREVIOUS (possibly crash-interrupted) session's
# transcript — a crashed session never runs its own Stop hook, but the next
# start always runs this. It's ALSO wired to Stop for prompt capture on clean
# exits. Both paths call this same idempotent, locked script; concurrent runs
# are safe (one takes the lock, the other skips and is covered next time).
#
# The LOCAL commit is the durable guarantee; the push is best-effort (offline →
# retry next run). Transcripts are gzipped so no single file approaches GitHub's
# 100MB limit and the repo stays small.
#
# Usage:
#   save-transcripts.sh setup    — one-time: create the private repo + local clone
#   save-transcripts.sh          — archive new/changed transcripts, commit, push
#   save-transcripts.sh status   — show archive state

set -uo pipefail
export PATH="/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:$HOME/.local/bin"

# Live Oulala project transcript dir. Claude Code encodes the project cwd
# (/Users/<u>/.oulala) into a dir name by replacing '/' and '.' with '-', e.g.
# -Users-athenahu--oulala. Derived here so it tracks $HOME instead of hardcoding.
PROJECT_DIR="$HOME/.claude/projects/$(printf '%s' "$HOME/.oulala" | sed 's#[/.]#-#g')"
ARCHIVE_DIR="$HOME/.oulala/sessions-archive"
TRANSCRIPTS="$ARCHIVE_DIR/transcripts"
REPO_NAME="oulala-sessions"
LOG="$HOME/.oulala/logs/save-transcripts.log"

# Own lock, separate from the brain sync lock. mkdir-based = portable on macOS.
LOCK="$HOME/.oulala/.sessions-archive.lock"
LOCK_WAIT=30      # seconds a waiter blocks before giving up (next hook covers it)
LOCK_STALE=300    # a lock older than this = holder died → safe to break

ts()  { date '+%Y-%m-%d %H:%M:%S'; }
logl() { mkdir -p "$(dirname "$LOG")"; echo "[$(ts)] $*" >> "$LOG"; }

acquire_lock() {
  local waited=0 age
  while ! mkdir "$LOCK" 2>/dev/null; do
    age=$(( $(date +%s) - $(stat -f %m "$LOCK" 2>/dev/null || echo "$(date +%s)") ))
    [ "$age" -gt "$LOCK_STALE" ] && { rm -rf "$LOCK" 2>/dev/null; continue; }
    sleep 1; waited=$((waited+1))
    [ "$waited" -ge "$LOCK_WAIT" ] && return 1
  done
  echo "$$ $(date)" > "$LOCK/owner" 2>/dev/null
  return 0
}
release_lock() { rm -rf "$LOCK" 2>/dev/null; }

do_setup() {
  command -v gh >/dev/null || { echo "gh (GitHub CLI) required: https://cli.github.com"; exit 1; }
  gh auth status >/dev/null 2>&1 || { echo "Log in first: gh auth login"; exit 1; }

  if [ -d "$ARCHIVE_DIR/.git" ]; then
    echo "Archive already initialized at $ARCHIVE_DIR"
    mkdir -p "$TRANSCRIPTS"; return 0
  fi

  local user repo
  user=$(gh api user --jq '.login')
  repo="$user/$REPO_NAME"

  if gh repo view "$repo" >/dev/null 2>&1; then
    echo "Found existing $repo — cloning..."
    gh repo clone "$repo" "$ARCHIVE_DIR" -- --quiet
  else
    echo "Creating private repo $repo..."
    gh repo create "$REPO_NAME" --private >/dev/null
    mkdir -p "$ARCHIVE_DIR"; cd "$ARCHIVE_DIR" || exit 1
    git init --quiet; git branch -M main 2>/dev/null || true
    git remote add origin "https://github.com/$repo.git"
    gh auth setup-git 2>/dev/null || true
    printf '# Oulala session transcripts\n\nFull Claude Code session transcripts for the live Oulala assistant, gzipped and\narchived automatically on every session start *and* stop so no context is ever\nlost — including sessions that crashed (the next session to start sweeps them up).\n\nManaged by `bin/save-transcripts.sh`. Do not edit by hand.\n\nRead one:  `gunzip -c transcripts/<uuid>.jsonl.gz | less`\n' > README.md
    git add README.md; git commit -m "init session archive" --quiet
    git push -u origin main --quiet 2>/dev/null || git push -u origin HEAD:main --quiet 2>/dev/null || true
  fi
  mkdir -p "$TRANSCRIPTS"
  echo "Session archive ready: github.com/$repo (private)"
}

do_archive() {
  [ -d "$PROJECT_DIR" ] || exit 0
  [ -d "$ARCHIVE_DIR/.git" ] || { logl "archive not set up — skipping (run: save-transcripts.sh setup)"; exit 0; }
  mkdir -p "$TRANSCRIPTS"

  acquire_lock || exit 0
  trap release_lock EXIT

  shopt -s nullglob
  local srcs=("$PROJECT_DIR"/*.jsonl)
  [ ${#srcs[@]} -eq 0 ] && exit 0

  # Gzip each transcript whose source is newer than its archived copy (or new).
  # touch -r stamps the .gz with the source mtime so the next run skips it unless
  # the session has grown — keeps this idempotent and cheap.
  local f base dest
  for f in "${srcs[@]}"; do
    base=$(basename "$f")
    dest="$TRANSCRIPTS/$base.gz"
    if [ ! -e "$dest" ] || [ "$f" -nt "$dest" ]; then
      gzip -c "$f" > "$dest.tmp" 2>/dev/null && mv "$dest.tmp" "$dest" && touch -r "$f" "$dest"
    fi
  done

  cd "$ARCHIVE_DIR" || exit 0
  git add -A
  if git diff --cached --quiet; then exit 0; fi   # nothing new

  local n
  n=$(git diff --cached --name-only | wc -l | tr -d ' ')
  git commit -m "archive: $n transcript file(s) @ $(ts)" --quiet
  logl "committed $n transcript file(s)"

  # Best-effort sync. Append-only archive → rebase is clean; on the rare conflict
  # keep the local commit and reconcile next run rather than risk corruption.
  if git pull --rebase --quiet 2>/dev/null; then
    if git push --quiet 2>/dev/null; then logl "pushed"; else logl "push failed (offline?) — local commit kept, retry next run"; fi
  else
    git rebase --abort 2>/dev/null
    logl "pull/rebase conflict — local commit kept, will reconcile next run"
  fi
}

case "${1:-archive}" in
  setup) do_setup ;;
  status)
    echo "project:  $PROJECT_DIR"
    echo "          $(ls "$PROJECT_DIR"/*.jsonl 2>/dev/null | wc -l | tr -d ' ') live transcript(s)"
    if [ -d "$ARCHIVE_DIR/.git" ]; then
      echo "archive:  $ARCHIVE_DIR ($(ls "$TRANSCRIPTS"/*.jsonl.gz 2>/dev/null | wc -l | tr -d ' ') archived, $(du -sh "$TRANSCRIPTS" 2>/dev/null | cut -f1))"
      ( cd "$ARCHIVE_DIR" && echo "remote:   $(git remote get-url origin 2>/dev/null)" \
        && echo "unpushed: $(git log --oneline @{u}.. 2>/dev/null | wc -l | tr -d ' ') commit(s)" )
    else
      echo "archive:  not set up — run: save-transcripts.sh setup"
    fi
    ;;
  archive|*) do_archive ;;
esac
