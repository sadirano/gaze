# Agent notes (full)

The complete agent notes. AGENTS.md keeps only the rules that must hold before
any edit; read the section here for the subsystem you are changing.


gaze renders the Claude Code status line. It is a filter: JSON on stdin, one
line on stdout, run on every redraw. See README.md for the segment list.

## The one invariant

**Every failure degrades to a missing segment, never to an error or a guess.**
A status line that fails to print is worse than a short one, and a status line
that shows the wrong branch is worse than one showing no branch. That is why
almost nothing in here returns an error union to the caller - `git.find`,
`dirty.check`, `hoot.count` and `cache.read` all return null/`unknown` on any
problem, and the renderer simply omits that segment.

Do not "improve" this by propagating errors upward.

## Performance is the reason this exists

The shell scripts this replaced took ~620-690ms per render; gaze takes ~7ms.
Before adding anything, know what it costs:

- Arithmetic on the parsed payload is free. Add freely.
- **A process spawn costs 25-40ms on Windows** - roughly 5x the entire rest of
  the render. Only three exist (`git status`, and `hoot count` and `may badge`
  when their opt-in badges are on) and all are behind the interval cache in `cache.zig` for
  exactly that reason. A failed poll is cached like a success, and each runs
  under a deadline, so a missing or hung binary cannot cost every render.
- Reading a small file is ~0.1ms. That is why the branch comes from
  `.git/HEAD` directly rather than from `git`.

If you need a new segment that requires spawning something, put it behind
`cache.zig` with its own `--<name>-ttl` flag. Do not add an uncached spawn.

## Layout

| file | holds |
|---|---|
| `src/main.zig` | arg parsing, the render order, all formatting helpers |
| `src/git.zig` | `.git` discovery (dir, and the `gitdir:` file form) + branch from HEAD |
| `src/dirty.zig` | the `git status` call, behind the cache |
| `src/hoot.zig` | the `hoot count` call, behind the cache |
| `src/may.zig` | the `may badge` call (stock vs the weekly reset), behind the cache |
| `src/cache.zig` | atomically replaced, newline-terminated cache entries in the temp dir |
| `src/child.zig` | a collector's child process: no window, and on Windows in a job that ends with gaze |
| `src/stdio.zig` | stdout and stderr as Windows needs them driven: mode-checked handles, and a quiet exit once the reader is gone |
| `src/quota.zig` | appends each source's quota samples to its own durable log, deduped, under a lock on the state file |
| `src/codex_quota.zig` | `gaze codex-quota`: the JSON-RPC collector. Never on the render path |
| `src/codex_reset.zig` | `gaze codex-reset`: hoots on new forum topics about Codex resets |
| `src/quota_alerts.zig` | `gaze quota-alerts`: scheduled quota alerts, Claude hook inbox, and status-line marks |
| `src/agy_quota.zig` | `gaze agy-quota`: asks `agy usage --json` and records the Gemini windows. Never on the render path |
| `src/zai_quota.zig` | `gaze zai-quota`: fetches the Z AI credit-usage endpoint. Never on the render path |
| `src/codex_peek.zig` | Codex's limits, read from its session transcripts. Cached |
| `src/peers.zig` | the other sources' levels, read from their logs |
| `src/pace.zig` | the pace glyphs: activity profile, schedule and capacity. Cached inputs |
| `src/quota_report.zig` | `gaze quota`, plus the log parser and ratio learner pace reuses |
| `src/db.zig` | gaze-db's rebuildable SQLite index of the quota logs (the logs stay the authority) |
| `src/db_main.zig` | the `gaze-db` executable: `sync`, `rows`, `query`, `rebuild` |
| `src/sqlite.zig` | the thin SQLite binding gaze-db uses; gaze.exe never links it |
| `src/db_e2e.zig`, `src/codex_e2e.zig`, `src/stdio_e2e.zig` | end-to-end CLI tests against an isolated log directory |
| `src/test_codex_server.zig` | local app-server fixture for the Codex tests; never contacts Codex |

## Build and test

```
zig build -Doptimize=ReleaseFast   # x gaze :build also runs nix --sync-bin
zig build test                     # x gaze :test
zig build test-codex               # the Codex collector's unit and protocol tests
```

ReleaseFast is not a preference. A Debug build gives back most of the startup
win that is the whole point.

## More than one tool sends quota

gaze is the status line for Claude Code and for Antigravity, and they disagree
about quota: Claude names two fixed windows and reports what is SPENT,
Antigravity hands a map of buckets it names itself and reports what is LEFT.

`collectQuota` in `main.zig` is the only place that knows the difference. It
reduces either shape to `{source, windows[]}`, inverts Antigravity's fraction,
and anchors a `reset_in_seconds` countdown to an absolute timestamp - so the
renderer and `quota.zig` only ever see "how much is gone, by when". A third tool
is a third branch there and nothing else.

Each source owns `quota-<source>.log`, which is what keeps two tools sharing one
gaze from interleaving. Do not merge them back into one file: `tail -1` per
source is the read that matters, and a source column would put a grep in front
of every one of them.
The state file reconciles each named window across sessions before deduping:
while a window runs, lower usage and missing readings cannot replace its last
reading, unless the same sample raises another running window (only the
freshest session can) and the drop exceeds `drop_noise_pct` (5 points, well above one-point rounding flips). Idle 0% windows also keep their reset against countdown jitter until
usage appears, but a used window that reads 0% with a later reset was reset
early and takes the new window at once. A direct answer from a collector
(`Sample.direct`) cannot be an idle session's replay, so it
may lower a running window by itself: Agy refills an allowance without moving
its reset. The log marks those accepted drops with `!direct` so reconciling
readers take them too. Each answered window also has a raw
`!answer=name=pct@reset` field, even when the level stays unchanged. The reset
suffix is optional. Carried windows have no answer field. Writer state keeps
observation time per window. Collectors retry a busy writer lock for up to
25 ms and report an error if their answer fails to append. Renders never wait.
`!obs` records the oldest carried observation in each log row. A running
window restated within five points confirms the held level.

**A payload shape is not guessable from the outside.** Set `GAZE_DUMP_PAYLOAD`
to a path and run one session of the tool: it writes the raw stdin there every
render. Do that before writing a parser, not after.

## Two ways to learn a tool's quota, and when each is allowed

Claude Code and Antigravity are status lines: they hand gaze a payload, so their
logs write themselves for free. Codex is not, which leaves two routes, and the
distinction is load-bearing:

- **`codex_peek.zig` - read what the tool already wrote.** Codex records
  `rate_limits` into its own session rollouts, so gaze reads the tail of the
  newest one. No spawn, no request, and the sample is filed under the record's
  own `timestamp`, never the render time, so an old transcript stays old. A
  record without one is skipped (mtime moves with every later append). A
  sample no newer than the log's last line is dropped, checked under the state
  lock. This is the only route the render path may take, and even it sits behind `cache.zig`
  (`--codex-ttl`) because the walk costs ~1ms.
- **`codex_quota.zig` - ask the tool.** A spawn plus a daemon round trip.
  Authoritative and on demand, and **never callable from a render**. `main.zig`
  dispatches it as the `codex-quota` subcommand before the status line path
  begins, which is what keeps that rule structural rather than a convention.

Both routes name windows through `codex_quota.windowName`, so a sample recorded
by a peek and one recorded by a refresh cannot land under different names. The
two surfaces spell the fields differently - the app-server sends `usedPercent`,
the transcript `used_percent` - and that is the only thing that differs.

Z AI writes nothing to disk, so there is nothing to peek: `zai_quota.zig` asks
the vendor's usage endpoint directly (plan key from
the file `GAZE_ZAI_KEY_FILE` names, else the `ZAI_API_KEY` credential nix stores -
never a shell). It runs only as the `zai-quota` collector or from `quota`'s
refresh, with a 4 s deadline there and the empty `quota-zai.attempt`'s mtime
holding a failed fetch to one try per 5 minutes; the render path still only
ever reads `quota-zai.log`. A failed fetch records nothing, so the last good
sample stays in place. The two credit windows (`zai-5h`, `zai-7d`) render as
one standard bucket - blocks, pace and schedule like Claude's and Codex's -
with the plan level (kept beside the log in `quota-zai.level`, replaced
atomically and only after a sample has landed) woven into its id and name, the
ratio default derived from the plan's credit limits (lite 2000/10000 = 0.2)
until the log teaches one, and Z AI's peak window (Mon-Fri 06:00-10:00 UTC)
marked on the header. An idle window whose response carries no
`nextResetTime` logs as `zai-5h=0` with no `@reset` half: a resetless zai field
is a reading that reads 0% ("window reset since sample"), never a missing one,
and an idle week renders no reset time and stays out of the pace math; every
other source's resetless field is malformed again, as before the zai windows.

Agy has both routes. An open Agy session is a status line and writes
`quota-agy.log` itself; with none open, `agy_quota.zig` asks the tool:
`agy usage --json` prints one JSON object and opens no session and no
updater. `command.data.groups[]` holds the allowances, and only the
`Gemini Models` group is recorded: its `gemini-5h` and `gemini-weekly`
buckets carry `remaining_fraction`, inverted as the payload's is, and an
RFC 3339 `reset_time`. The answer must say `status` `SUCCESS`, and both
buckets must carry a fraction within 0..1 and a reset still ahead, or
nothing is recorded - so both routes write the same window names in the
same line.

Before adding a third tool, look for what it already writes to disk. gaze reads
`.git/HEAD` rather than running `git`, and this is the same move.

The collectors start their tool through `child.zig` (`codex app-server`,
`agy usage`). On Windows, it starts the child suspended without a console
window. The child inherits gaze's lifetime job at creation, then joins its
own kill-on-close job before resuming. A job setup failure aborts collection.
Closing the collector's job handle ends its tree, and Windows closes the
lifetime job when gaze exits. On POSIX, cleanup kills the collector's process
group. Teardown ends the tree before cancelling the read and keeps the local
pipe handles open until the read has stopped.

## gaze quota

`gaze quota` is an explicit report over each source's own
`quota-<source>.log`. `--no-refresh` or `GAZE_QUOTA_NO_REFRESH=1` limits it to
reading logs. With automatic refresh enabled and `GAZE_QUOTA_NOW` unset, it
refreshes Agy via `agy_quota.zig` if `quota-agy.log` is missing or at
least 15 minutes old (`--refresh` forces it). A refresh that records nothing
leaves the last good sample in place, and the empty `quota-agy.attempt` stamp
holds the next try off for the same 15 minutes: a missing or hung Agy costs one
ask per interval, never a 20 s wait on every report.
Z AI refreshes via `zai_quota.zig` when the log is at
least 5 minutes old and a key is configured - without one its bucket is absent.
It computes the remaining 5h windows, learns weekly cost
per 5h point from log history, and prints a table, `--brief`, or `--json`.
`--hours` adjusts active time per day. `GAZE_SOURCES` (or `--sources`, on the
report and the status line alike, parsed by `sources.zig`) lists the tools a
person uses; unset is auto, which hides a never-sampled bucket and spawns Agy
only once `quota-agy.log` exists, while a listed tool shows even unsampled.
The status line's peers read `GAZE_LINE_SOURCES` first (then `GAZE_SOURCES`)
and render a list in its own order; Z AI is a peer (`Z`). `GAZE_QUOTA_NOW` overrides the clock for
tests. Missing logs appear as unsampled buckets; this command is never called
from the status-line render path (its log parser and ratio learner are, through
`pace.zig`, behind the pace cache).

## gaze quota-alerts

Run `gaze quota-alerts check` once a minute after the quota collectors.
It uses reconciled rows for Claude. For Codex, Agy, and Z AI, it compares
consecutive raw collector answers per window. Collector answers alone
determine refills, usage and reset expiry, and confirmation age for those
tools. Session data and legacy rows without answer fields supply no answers.
A weekly drop of at least 20 points qualifies when the previous reset is
more than 120 seconds ahead of the drop, using the preceding answer’s raw
reset for collectors. Unchanged and later resets qualify.
Reset differences of up to 120 seconds count as the same window.
A collector answer whose reset moves back further than that is the week before
the refill, still being served. It is skipped until it has persisted for 30
minutes since the last newer answer.
Each event sends a hoot at level `alert` with tag `gaze`. A newer refill
replaces the active event for the same weekly window. An event ends when
usage reaches 80% or the current reset arrives. An idle Z AI refill without
a reset alerts immediately with “Reset time unknown” and expires after
seven days unless usage reaches 80% or a credible reset becomes available.
A later reset updates expiry and adds no hoot.
The status line reads only `quota-alerts.state` to show a `refill:<tool>` mark
for each active event.

Use `gaze quota-alerts inbox` as a Claude Code `UserPromptSubmit` command hook.
It reads `session_id` from stdin, prints each active refill once per session,
and asks Claude to inform the user, propose fitting `may` items for that
tool, and wait for permission to start. It exits 0 and spawns nothing.

Codex, Agy, and Z AI also get one `warn` hoot per unconfirmed episode.
The oldest outstanding collector answer determines confirmation age. A log
with no collector answers starts aging when the checker first finds it. At 30 minutes without
confirmation, two failing checks at least five minutes apart are required.
Sleep or a gap over six minutes restarts that wait. A new confirmation ends
the episode once the readings are fresh. An answer that omits a window leaves
that window's age in place until its known reset passes. Missing logs and tools outside `GAZE_SOURCES` are
skipped. Restricted checks preserve the skipped sources' events and seen marks
until their pending rows have been processed. An unreadable log keeps its prior
state while the other sources continue. The inbox and status line apply the same filter,
and an event hidden by the inbox filter stays eligible for delivery.

Known limits

- A restricted check after sleep or an outage can leave a skipped source’s warning delay running.
- Separate confirmations after clock rollback can leave a warning latched.
- If the first check that would cover a source cannot read its log, a refill recorded just before that check can be missed.
- A failed check reports nothing and exits 0; its alerts wait for the next check that succeeds.

The first check seeds state silently, as does recovery from old or damaged
state or an invalid log cursor. Check verifies the saved row at its byte
offset and reads complete appended rows in 64 KiB chunks, in file order.
This includes rows recorded after a clock rollback. A newly appearing source
can alert on transitions since it was first found missing.
State lives in `GAZE_QUOTA_DIR` or the usual quota directory. A separate
lock serializes check and inbox updates. State is atomically replaced before
any hoot or hook output. Marks are kept per event and pruned as events end.
At 256 marked sessions, the least recently notified session is evicted to
admit a new one. An evicted session can receive an active event again.
State over 2 MiB is treated as damaged. The limit allows ample room for the
256 session IDs and their active delivery records.
`GAZE_QUOTA_NOW` sets the test clock.

`gaze codex-reset` keeps the forum search. Quota alerts own refill detection
from logs for all four tools.

## gaze-db

`gaze-db` is a separate SQLite-linked executable that indexes the per-source
quota logs into `quota.db` beside them. The logs remain authoritative, and a
`rows` or `query` call syncs the index before reading it. `gaze.exe` does not
link SQLite or call this executable on a render. The schema starts at version
1 (`PRAGMA user_version`); the reconcile `rule_version` lives in
`src/db.zig`. Bump `rule_version` whenever `parseLine` or
`quota.reconcileWindow` changes meaning, so the next sync rebuilds the index.

## Pace glyphs

`QUOTA_PLAN_<TOOL>=<days>d:<pct>` sets a weekly target for Claude, Codex, or
Agy (both allowances). Until the deadline, pace judges progress toward that
percentage and capacity to the deadline. Afterward, it paces the rest toward
the real reset. A plan never applies to a rolled-forward week whose logged
reset has passed; `gaze quota` reports that plan unavailable.

`src/pace.zig` is the one evaluator behind both the status line glyph and the
`schedule` line of `gaze quota`. Never compute a glyph anywhere else.

- **Two activity models, on purpose.** The schedule ("even burn") weights each
  hour by how often it saw use. An hour counts once per day, never once per
  sample, because the log writes one line per point moved. Capacity (the `--`
  test) asks when you *could* spend, so it takes the profile's busiest
  `QUOTA_ACTIVE_HOURS` hours as fully available. Pricing capacity by past use
  made a quiet week read as unrecoverable. `--` wins when the two disagree.
- **Cache history, never the answer.** Only the ratio and profile are cached
  (`gaze-pace-*` in the temp dir, `--pace-ttl`). The glyph is recomputed from
  the payload on every render, so it cannot outlive a reset.
- A reset already passed, or an implausible level, means no glyph. Never guess
  about the new window.

## Showing another tool's level honestly

`peers.zig` renders a source's log that this session did not write. A number
from another process is stale by construction, so two rules keep it from
lying: a window past its `reset` reads as 0% (a floor: whatever was spent since
is unknown), and a sample older than `stale_after_s` is marked `~`. The number
is percentage USED, and a tool with several independent allowances shows its
least-used one. `--peer-pace` adds that allowance's weekly glyph, through the
same `pace.weekly` and `pace.cachedInputs` as the own tool's, never a copy.
If you add a third display rule, make
sure it also fails towards "say less" rather than "guess".

## Changing the rendered line

The cached-token segment shows a countdown to the prompt-cache expiry Claude
Code reports when caching has been observed. A cold cache shows `cold`; the
countdown describes the reported expiry, not a promise that the next request
will hit the cache.

With hoot on, the render also hoots once per cache window when the time left
drops under `--cache-warn` minutes (default 10), so a session left alone can
be picked up while warm. A marker in TEMP keyed by session id holds the expiry
already warned about; it is written before the spawn, so the spawn happens at
most once per window. A TTL not above twice the lead (a 5m cache) never warns.

The unit tests cover the formatting helpers (cost grouping, token suffixes,
duration units, the alias-relative path, HEAD parsing, cache staleness). They do
not cover the assembled line.

For that, diff against a reference implementation over a spread of payloads -
zero cost, sub-cent cost, missing `rate_limits`, a detached HEAD, a path outside
any alias, a sibling directory sharing an alias prefix. The last one matters:
`/srv/proj/owl-extra` must not render as a subdirectory of alias root
`/srv/proj/owl`, and a naive prefix check gets it wrong.

## Windows notes

gaze is developed and used on Windows. It builds elsewhere, but off Windows the
clock is UTC, pace learns no activity profile (it falls back to the wall
clock), and the default state directory is `$XDG_STATE_HOME/gaze` or
`$HOME/gaze`.

- Local wall-clock time comes from `GetLocalTime`, to avoid carrying a timezone
  database for two digits. Other platforms fall back to UTC.
- stdout and stderr are reached only through `stdio.zig` (`stdio.stdout()`,
  `stdio.stderr()`, `stdio.write`), never `Io.File.stdout()`. Git Bash hands a
  child a pipe opened for overlapped I/O, which Zig's synchronous write path
  treats as unreachable once the pipe fills; the handle's real mode picks the
  path. A reader that closed early (`| head`) ends the process quietly, exit 0.
  A test in `stdio.zig` fails on any raw handle in `src/` (a new source file
  goes into its list), and `stdio_e2e.zig` runs both executables against a
  reader that is already gone. On Windows it also compares the output of
  `gaze-db rows` with a reader paused until the overlapped pipe fills.
- `{d:0>2}` on a **signed** integer formats with an explicit `+`. Cast to
  unsigned before zero-filling, or you get `$1.+42`.
- The `statusLine` command in settings.json is run **through a shell**, so the
  path must use forward slashes. A backslash path reaches the shell as escape
  characters and collapses (`C:\a\b.exe` -> `C:ab.exe`, "command not found"),
  which presents as "gaze is broken" rather than as a config error.

## Testing changes to the rendered line

Beware two traps that make a working binary look broken:

- **Shell-mangled test payloads.** `echo '{"cwd":"C:\\x"}'` emits `C:\x` under
  some shells, which is invalid JSON, and gaze correctly prints `> ?`. Build
  payloads with a JSON library or use forward slashes in test paths.
- **Git Bash path translation.** MSYS rewrites POSIX-looking arguments and env
  vars when handing them to native binaries, so `NIX_ALIAS_PATH=/srv/x` may not
  arrive as written. `MSYS2_ARG_CONV_EXCL='*'` disables it for a test run.
