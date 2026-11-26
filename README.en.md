<p align="center">
  <a href="README.md">中文</a> · <b>English</b>
</p>

# Remove-The-Fucking-Claude

A single-file bash tool that strips `Co-Authored-By: Claude` out of your git history in one shot: it rewrites commit messages, force-pushes safely, and rebuilds the GitHub Contributors sidebar index — so the avatar disappears for good.

## Quick Start

Requires `bash` and `git`. The rewrite prefers `git-filter-repo` (auto-installed via pip if missing); refreshing the GitHub sidebar needs an authenticated `gh` CLI (optional).

First confirm where the trailers come from — which commits carry them:

```bash
git log --all --format='%B' | grep -niE 'Co-Authored-By:.*Claude'
```

Then drop `rm-coauthor.sh` into your `PATH` or call it directly inside the target repo — and **always dry-run first**:

```bash
cd /path/to/your-repo
/path/to/rm-coauthor.sh --dry-run    # diagnose only; list affected commits, change nothing
/path/to/rm-coauthor.sh              # full run after review: rewrite + force-push + refresh
```

Before touching history the script writes a full `git bundle` backup to a temp directory and prints the rollback command. The confirmation prompt only appears on an interactive TTY, so it runs unattended in CI.

## Usage

```text
./rm-coauthor.sh [options]
  --dry-run             Diagnose only: list affected commits, change nothing
  --all                 Remove every Co-Authored-By line (Claude only by default)
  --pattern <regex>     Custom regex matched per message line (^ = line start), e.g. '^Co-Authored-By:.*GPT'
  --no-push             Rewrite local history only, no force push
  --no-refresh          Rewrite and push, but skip the GitHub sidebar refresh
  --all-branches        Force-push every local branch (current branch only by default)
  -h, --help            Show help
```

Typical combinations:

```bash
./rm-coauthor.sh --all                              # strip every co-author trailer
./rm-coauthor.sh --pattern '^Co-Authored-By:.*GPT'  # target a different assistant
./rm-coauthor.sh --no-refresh                       # not a GitHub repo: rewrite + push only
./rm-coauthor.sh --all-branches --no-push           # clean all local branches first; push yourself
```

## How It Works

1. **Diagnose** — scan commit messages across all local branches and list the ones matching the regex (`--dry-run` stops here).
2. **Rewrite** — prefer `git filter-repo --message-callback` to delete matching lines. If filter-repo is absent, auto-install it via pip/pipx; failing that, fall back to `git filter-branch + sed` (the fallback path does not touch tag messages, and the script warns).
3. **Force-push** — `git push --force-with-lease=<branch>:<old-sha>`. The lease baseline is recorded before the rewrite: filter-repo deletes `refs/remotes`, which degrades the default lease check, so naming the old SHA explicitly keeps the safety net working — if someone pushed in the meantime, the push is refused.
4. **Rebuild the index** — after a rewrite GitHub still caches the old avatar in the Contributors sidebar. The script triggers a stats-index rebuild via the `gh` API: set a temp branch as default → rename the default branch twice → switch back. If `gh` is unavailable it prints manual instructions instead.

## Safety Design

- Full `git bundle` backup before any change, including a refs manifest; the rollback command is printed (cloning the bundle gives you the pre-rewrite repo).
- Every push uses `--force-with-lease` — never a blind overwrite of the remote.
- Only trailer lines in commit messages are removed; author and committer are untouched, and SHAs of non-matching commits stay the same.
- Pre-flight checks: must be inside a git repo, not on a detached HEAD, no uncommitted changes to tracked files, valid non-multiline ERE pattern. Untracked files — including the script itself kept in the repo — are untouched by the rewrite and never block the run.
- Post-rewrite verification: if any commit still matches, the script aborts before pushing.

## Troubleshooting

**History is clean but the sidebar avatar is still there?** That's expected, not a failed rewrite. GitHub keeps two datasets: `/graphs/contributors` (Insights) is computed live from author fields and goes clean immediately, while the Contributors sidebar on the repo home reads an **independent, lagging stats index** that never syncs with git in real time — an undocumented GitHub quirk, which is exactly why step 4 exists to force a rebuild.

Work down the verified ladder, lowest risk first:

| Method | Action | Reported effectiveness |
|--------|--------|------------------------|
| Hard refresh | Ctrl+Shift+R / incognito window | rules out browser/CDN cache |
| Empty commit | `git commit --allow-empty -m reindex && git push` | occasionally |
| Switch default branch | Settings → Branches, switch away and back | sometimes |
| **Rename the default branch** | switch default away → rename twice → switch back (what this script automates) | **most often reported to work instantly** |
| Private↔Public toggle | make private, then public again | several "refreshed immediately" reports |
| Delete & recreate repo | rebuild under the same name | guaranteed but loses stars/PRs/issues — not recommended |

Note: **if history is already clean, re-running this script exits at the diagnosis stage with "no matching commits"** and does not refresh on its own — apply the rename from the table manually, or replay the script's step 4 via `gh api`.

**Ghost avatars aren't just about Claude.** Any co-author email that once appeared in history but shouldn't show anymore (a deleted account, a throwaway address, Cursor or other tools) triggers the same sidebar staleness — `--all` and `--pattern` cover those cases too.

## Preventing a Recurrence

- Review commit messages before AI tools commit, or disable the automatic trailer in the tool's config (Claude Code has settings for this, with no cross-version stability guarantee).
- Run `./rm-coauthor.sh --dry-run` periodically in CI as a tripwire — it skips confirmation off a TTY and only flags when commits match.
- Marking AI participation honestly is defensible ethics, but project attribution should credit the humans who actually contributed — a tool's fingerprint belongs in the docs, not in commit trailers.

## Caveats

- **Old SHAs become invalid** — external links, PRs, and issues referencing them will break; collaborators must re-clone or `git reset --hard origin/<branch>`.
- Existing forks don't sync automatically; fork owners need to be notified.
- If other branches or tags still point at the old history, the script warns and suggests re-running with `--all-branches` plus `git push --force-with-lease origin --tags`.
- During the refresh the default branch **briefly ceases to exist** (that's what renaming means): Vercel/Netlify deployments hardcoded to `Production Branch = <name>` may error for a few seconds and recover once the name is restored; stars, watches, and forks all survive (they reference owner/repo, not branches).
- The sidebar index may take a few minutes to rebuild — hard-refresh (Ctrl+Shift+R) to verify. If it lags for hours, toggling Private↔Public is a last resort.
- On shared, mission-critical repos, coordinate with collaborators before force-pushing or renaming — don't do it unilaterally.

## License

The script's header comments document the full implementation. No extra dependencies; one file, ready to use.
