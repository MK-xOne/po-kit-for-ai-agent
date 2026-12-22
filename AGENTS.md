# po-kit for agents

How a coding agent (or a person) uses the `po` command in a repository that has
a `po.toml`. Read it, and the newest release in `CHANGELOG.md`, at the start of a
session that touches an item. Full reference: `README.md`. Per-project settings:
the repo's `po.toml`. Installed version: `po version`.

Two roles: the **PO** (product owner) opens, verifies and closes items and owns
every backlog status; **devs** each work one item in its own worktree.

## Everyone

- **Evidence is `po stamp`.** Run it in the item's worktree after the gate
  passes. It runs the gate itself and writes `gate-<n>.txt`. Quote its block
  verbatim; a hand-typed result is never evidence.
- **Read-only, use freely:** `po status` (open items, owners, idle time,
  worktrees, dirt; `--idle <minutes>` flags stalls), `po fresh <v>` (is the
  branch behind main), `po kickoff <v>` (the item's spec section and the rulings
  since the last boundary), `po events` (the gate event log: every `po stamp`
  run, pass or fail, and every `po open` and `po close --commit`; a failed
  stamp shows its failing leg's last 40 lines and names its full log; last 10,
  `--all`, `--json`), `po serve [--bind <addr>] [--port <n>]` (a read-only web
  viewer of those events, loopback by default; run it only when asked, it stays
  up until stopped; `po-dashboard --url <events url>` is the same as a desktop
  window, also only when asked; `--team-url <feed>` or `PO_DASHBOARD_TEAM_URL` adds its Team view, `--decisions-url <feed>` or `PO_DASHBOARD_DECISIONS_URL` its read-only Decisions view; a new event fades in, 60 s), `po dispatch --plan` (who would get which ready item), `po team [--json]` (the Team-view feed from the manifest roster, the events and the backlog owner column), `po version` (the installed tag), `po doctor` (does
  every adopter's manifest still work under the installed po, and which optional
  keys could it adopt).
- **Setup steps:** `po setup list` (read-only) shows the setup steps recorded at
  each close that nobody has confirmed yet. Whoever does a step confirms it:
  `po setup confirm <version> <n> --by <name>`.
- **The PO's only:** `po open`, `po close`, `po prune`, `po dispatch` with `--commit`, `po land`
  and `po land record`, and every backlog status. Without `--commit` they print a plan and
  change nothing (`po land --dry-run` likewise); a dev may run them that way to check.
- **Exit codes:** 1 usage, 2 manifest or repo, 3 backlog disagreement, 4 a gate
  leg or count failed (nothing written), 5 REBASE REQUIRED, 6 refused by the
  item law, 7 the close hook failed (the boundary stands), 8 an item is idle
  past `--idle`.
- **A defect or a missing feature in po** is reported to the PO, not patched
  from inside another project's item.

## Devs

1. `cd` into the worktree the prompt names, then `pwd`.
2. Do the item. Gate with the repo's own command (e.g. `./check.sh`).
2b. Write the spec's `Setup after install` section: per step the machine, the exact
   command, who does it and how to check it worked (a table, see README), or the
   single word `None`. Where the manifest sets `[close] require_setup = true`, the
   PO's `po close` refuses an item without it.
2a. An item that changes or replaces a behaviour updates or deletes the tests that pinned the old behaviour, in the same commit. A new test is added beside them only for what is new. Report lists the tests changed or deleted (names) or says `none pinned the old behaviour`.
2c. **Test rigs** (a script that starts processes and waits on them) source `lib/po/rig.sh` and
   route every wait through it: `rig_wait <pid|cmd> <timeout>` returns the moment the watched
   process exits non-zero, with its last output lines, and never waits out the timeout after a
   failure (124 only when the timeout truly passes); `rig_fail <msg>` prints the error, kills the
   rig's child processes and exits 1. A plain error must end the rig at once, never look like a hang.
   Every wait loop calls `rig_progress <msg>` at least every 60 s (`rig_wait` does it for you), so a
   rig never prints nothing for longer than the watchdog's limit; a watchdog reads that limit from
   `rig_silence_limit` (`[rig] silence` in po.toml, default 400), never from a number of its own.
3. `po status` first: a `needs rebase` on your branch line means main moved,
   so `git rebase <main>` before you stamp (a stamp of a branch behind main is re-done
   after the rebase anyway). Then `po stamp` in the worktree; on exit 4, fix and run it again.
   A manifest with `[stamp] evidence = [...]` makes `po stamp` read each named file's first line (`commit <id>` naming HEAD, `-dirty` exactly when dirty) after the gate and copy it into the block as an `evidence` line; a file of another commit fails the stamp (exit 4): rerun the rig at the current HEAD.
3a. **Tiered gate** (where the manifest sets `[stamp] tier = "fast"`): your `po stamp` runs
   only the test files whose `# covers:` line names a file you changed, plus the smoke set;
   the block says `tier: fast, <n> of <m> checks`, or `tier: full (fast fell back: ...)`
   when a changed file is covered by no test. A new test file gets its own `# covers:`
   line (the paths it exercises) in its first 30 lines. po-kit's own public suite is split
   into section files, `tests/test-*.sh` (each with a `# covers:` and a `# needs: tests/lib.sh`
   line; the helpers are in `tests/lib.sh`), which a fast stamp runs only when selected,
   beside the blocks left in `tests/run.sh`, which always run. `po land` stamps the full suite;
   a `STAMP FAILED` from it after your fast stamp passed means a test outside your
   `# covers:` lines broke: fix it and widen the line in the same commit. `po close` by
   hand needs `po stamp --tier full`.
4. Report: `po report [--note <text>]...` prints the report block (files changed,
   the newest stamp verbatim, numbered notes) from a fresh stamp; exit 4 if it
   is stale.
5. In a project whose manifest has a `[land]` section (`po land` closes items): commit
   before you report, as the item commit (`v{version}: {title}`, one commit), `po stamp`
   again at dirty 0, and only then REPORT; there is no commit prompt. Once the spec
   reviewer's `SPEC MET` is recorded, `po land` rebases, stamps, closes and pushes your
   item with nobody at the keyboard, and a conflict or a failed gate comes back to you as
   one `FIX?`. A `Changelog:` fenced block in your REPORT is the changelog entry it lands,
   unless your commit edits the changelog itself (never both).
   Elsewhere: stop without committing until the PO says to commit; then commit and
   `po stamp` again at dirty 0.

## PO

`po open` → the dev's brief (`po kickoff` is its mechanical half) → verify with
`po stamp` → rulings → commit → `po close` → `po prune`. Before `po close`,
`po fresh` must pass; when main moved, rebase the item branch and re-stamp.
po itself never pushes: pushing is the PO's own step after a close, unless the
manifest names a push command for `po land` (below). Verify also checks
that no outdated test was left behind: for a changed behaviour, search the tests
for the old name, flag, output or exit code, and send back any that still pins it
(or passes only because it no longer checks anything).

**`po land` (v0.181).** `po land record <v> --spec-met --by <who> [--ref <id>] [--report-file <f>]
[--changelog-file <f>]` records the item's SPEC MET outside the worktree (in the git dir);
`po land <v>` then does the mechanical close in one command: refuses unless the item is DOING,
its worktree clean, its branch one item commit (or none) and the newest stamp names that tip;
rebases onto main when behind (a conflict is aborted, the worktree left as the dev had it, exit
5); `po stamp` (a failure is exit 4, the worktree left at the rebased tip with the old tip
printed); `po close --commit` with a body built from the stamp, the record and the REPORT (its
`Memory:` line, else `nothing new learned`), the changelog block as one more file of the same
admin commit (`po close --changelog-file`, under `[close] changelog`); then the `[land] push`
command (a failure is exit 7, the close stands; no key, no push). stdout is one line, `land:
OK|REFUSED|CONFLICT|STAMP FAILED|CLOSE FAILED|PUSH FAILED ...`; the `PUSH FAILED` line carries
the cause, `land: PUSH FAILED (exit N) push: <the command> output: <l1> / <l2> / ...` (the last 5
non-empty lines of the command's output, or `(none)`; a URL's user and password shown as `***`),
so read it before asking for the log; `--dry-run` prints every check
and step and runs nothing. When main gains only admin commits while the land's stamp runs (an item
opened, a status, a backlog row), none of them changing a path the item changes or a path the gate
reads (the manifest; with `[stamp.fast] ignore`, every path outside its entries; without it,
`po.toml`, `lib/`, `bin/`, `tests/`, `private/` and `[stamp] test_files`), the land rebases the
stamped tip over them and keeps its stamp (v0.247): stderr says `land: main advanced by <n> admin
commit(s) during the stamp (<hashes>); rebased <old> to <new>, stamp kept` and the close body
names both tips. A project may list subject prefixes in `[land] keep_prefixes` (v0.276, e.g.
`["spec:"]`): commits starting with one count as admin for this rule, the path rules still apply,
and the line says `admin or spec commit(s)`. Any other advance ends as before, `land: CLOSE FAILED (exit 5) REBASE
REQUIRED ...`, and a second advance during that rebase ends `land: REFUSED main moved twice
during the stamp; run po land again` (exit 6, nothing closed): in both cases run `po land` again.
A by-hand `po close` still refuses a branch behind main, by an admin commit too. It judges nothing: SPEC MET stays the reviewer's, the diff read the
PO's (after the land), and an item that waits on a ruling is held, never landed.

**Gradle projects.** With `[gate] test_format = "gradle"` the stamp counts tests from the JUnit XML reports (`[gate] test_results_glob`, default `build/test-results/**/*.xml`) the test leg wrote, only those newer than the leg's start. Gradle skips an up-to-date test task and then writes no new reports, which exits 4 ("no test report newer than its start"): the leg's command must force the run (for example by running the clean-test task first).

**One stamp at a time.** `po stamp` holds a per-host, per-user lock (`PO_STAMP_LOCK`; default `$XDG_RUNTIME_DIR/po-stamp.lock` if that directory is writable, else `${TMPDIR:-/tmp}/po-stamp.lock`; `/tmp` may be private to a sandbox, so a shared host needs `PO_STAMP_LOCK` on a path every runner can write; a lock that cannot be opened prints `po stamp: cannot open the stamp lock <path>; stamps are not serialised` and the stamp goes on) while its gate runs; a second stamp prints `po stamp: queued behind <repo> <item> (pid <n>, running <m> s)` and waits (its block then shows `queued <n>s`), up to `[stamp] lock_wait_secs` (default 3600), then exits 75 with no gate file: wait and rerun, never start stamps in parallel by hand. `PO_STAMP_LOCK_HELD=1` skips the lock. **One lock order (v0.253):** the stamp lock first, the display lock second. A stamp started under a display lock that some wrapper already took (`PO_DISPLAY_LOCK_HELD` set) does not wait for a busy stamp lock: it prints `po stamp: the display lock is held ...; giving up now ...` and exits 75. Start the stamp itself through the display runner (so the runner takes the stamp lock before the display), not a script that stamps inside one. **A stamp refuses with exit 6** when its item was landed under it: `po stamp: <item> was landed or removed while this stamp waited (worktree gone | status DONE); nothing to stamp`, or `po: <dir> no longer exists (the item may have been landed); nothing to stamp` from a removed directory. Nothing is written and the lock is released; this is not a gate failure, so do not rerun it: the item is closed.

**A killed stamp cleans up after itself.** `po stamp` stopped by SIGTERM, SIGINT or SIGHUP stops its leg's scope, frees the stamp lock and exits 128 plus the signal (`po stamp: terminated by <signal>; leg <name> stopped`); after a SIGKILL the host's next stamp stops the leftover `po-stamp-<pid>-*` scope. Stop a stamp with a plain `kill <pid>`; never `kill -9` it.

**A running stamp is visible.** While a stamp runs, `po status` prints `stamp running: leg <name> <m>m<s>s, total <m>m<s>s` under its item (the leg it is in, how long that leg has run, how long the stamp has run), and after it `last stamp: <total> (slowest leg <name> <m>m<s>s)` from the events log; `po status --json` carries the same as `stamp` and `last_stamp`. Before you ask whether a gate hangs or rerun it, read that line: a leg far over its usual time is the one to report. The stamp keeps the line in `po-stamp-progress/<item>` in the repository's common git directory and removes it when it ends; never write or delete that file by hand.

**A gate that needs no display (v0.246).** `[gate] display = "none"` in the manifest says the gate opens no window of its own (the only value; `po stamp` ignores it). The host's `run-scoped` then takes no display lock for `po stamp` or `po land` of that repo, and prints `run-scoped: gate needs no display; display lock not taken`. A repo whose tests open windows starts each one through `run-scoped` itself, so the lock is held only while a window is open.

**Slow gate trigger.** Every stamp event records the seconds it took, and `po events` and the dashboard mark a run over `[stamp] slow_after` (default 300) as `slow`. When a gate goes over about 5 minutes, the PO adopts the tiered gate (v0.182: `[stamp] tier` and `[stamp.fast]`, a `# covers:` line per test file): item stamps run fast, `po land` and `po close` want a full stamp at the tip, and `po release <N> --write` wants a full stamp of main's tip in the main checkout (`po stamp --tier full` there first; the release commit then touches only `CHANGELOG.md`). `po events` marks a fast run `fast`; `po events --trend` counts full stamps only.

## Asking the owner

An agent that asks the owner for a decision gives the ask a kind, so the Decisions view
can show it as a card. The ask carries an `id` (the ask's own message id) and its
`waiting_for` line.

- **Choice:** one clear question and two or more options, each with a label and a one-line
  description; the recommended option first and marked `recommended`. The two-way
  approve or deny becomes a two-option choice, e.g. `Approve the import screen?` with
  `Approve (recommended): ships as specified` and `Deny: back to spec`.
- **Action:** the machine, numbered steps and `done_when`, following six rules. A card that
  breaks one is refused by `ask-mk` and shown as `unformatted` on the dashboard.
  1. One command or one click per step; never a chain (`&&`, `||`, `;` or a newline), and a
     pipeline counts as one command.
  2. `sudo` is the first word of a step of its own, never inside a chain.
  3. Every step has an `expect`: what the person should see after it.
  4. Nothing to fill in: no placeholders such as `<package>`.
  5. `done_when` is one line of at most 120 characters asking for "pass", or the name of what failed.
  6. `machine` names exactly one machine; a card on two machines is two cards.

  Example: machine `the build host`; step 1 `restart the viewer`, expect `no output`; step 2 `open the
  page`, expect `the page shows the new tag`; `done_when` `Answer "pass", or the step that failed.`

An action holds only commands that run as written: no placeholders such as `<package>`.
If an input is not ready (a file not yet delivered, a package not yet built), do not post
the card yet. Each command sits in its own copy-paste code block and names where to run it.

**A look card is posted only when its item is in the current bundle:** rebuild the cumulative
bundle first. The card names the build with `requires` and carries no install command. A card
with a placeholder, a bare install-file name, an install step beside `requires`, or a `requires`
that is not the current bundle is not shown, and its asker gets one `FIX?` with the reason.

**A look card reaches the owner only when ready** (three checks, all before the owner is asked):
1. *Step check*: a reviewer, never the card's dev, runs every step on the build host against the
   bundle's package. Each step says exactly where to click or what to type, with its `expect` (what
   the owner should see); the card lists every `fixture` it needs (`[]` for none). A failed or vague
   step goes back to the dev as one `FIX?`, never to the owner. The card then carries `checked_by` and
   `check_sha256`; a rebuilt bundle or an edited step needs a new check.
2. *Build check*: the owner's machine has that exact build installed and confirmed (its commit too).
   A downgrade is refused when the owner's saved data is at a schema the older build cannot read;
   otherwise the data is copied first and the card names the copy (`snapshot`).
3. *Prepared ahead*: every fixture is present on the owner's machine.
Until then the card is held and never shown. An answer given on another build is not a ruling: the
dashboard shows `not sent: wrong build`.

An ask without these fields shows as `unformatted` and may wait longer.

## Releases and the pre-release review

A pre-release review (the test review, a code review) is read-only and runs alongside
the release; it never holds release N. Release N is cut on schedule. Only the fixes on
the reviewer's list ship, as the patch release N.1 (then N.2 for a later list); every
other item waits for release N+1, the next full release.

Each release entry in `CHANGELOG.md` opens with a `### Setup after install` block:
every setup step of the release's items in order, or the word `None`. The steps are a
markdown table with the columns #, Machine, Command, Who, Check: one row per step or per
group of steps (a row may name its items, e.g. `(v0.74-v0.87)`).

`po release <N> --setup` prints that block from the recorded steps (`po setup list`) of the items the entry names, and `--write` inserts it under the `## Release N` heading of `CHANGELOG.md`; paste nothing by hand.

Where the manifest sets `[release] review = true`, `po release <N>` refuses unless a `test review: ... release-N` row exists; `po release <N> --open-review --commit` adds it.

A patch release is the annotated tag `release-N.1` with a CHANGELOG heading
`## Release N.1 (YYYY-MM-DD): <theme>` that lists only the reviewer's fixes. Its items
are those the reviewer listed, nothing else.

## When po-kit changes

po-kit ships in releases that bundle several items. Each release's
`CHANGELOG.md` entry has **Agents** lines (what agents must now do) and
**Adopt** lines (optional manifest keys a project may turn on, by its PO's
admin commit).

## Memory write-back

At a retry, a hang, a rollback, a refused action, a second attempt at the same step, or a ruling received (a rule on how the team works, not a decision about one product), the task is not done until a memory proposal is filed or "nothing new learned" is written in the report. A memory reads "next time X, do Y, because Z", carries when it stops applying, and a shipped-feature summary or a project decision is a changelog or project-record line, not a memory.
