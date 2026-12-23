# gaze

The Claude Code status line, as a native binary.

Claude Code hands a JSON blob on stdin and prints whatever single line comes
back, on every redraw. gaze renders that line in **~7ms**. The PowerShell and
bash scripts it replaces took **~690ms** and **~620ms** on the same machine and
the same payload - and ~95% of that was starting a language runtime in order to
do about a millisecond of arithmetic.

```
(proj) src/core > Opus 5  main *dirty  42% @2h15m / 88% @3d4h  #37%  @1.3M  $1.42  +142/-37  1h15m  15:38
```

| | median | vs gaze |
|---|---|---|
| **gaze** | **7.3ms** | - |
| `statusline.sh` (bash) | 619ms | 85x |
| `statusline.ps1` (PowerShell) | 687ms | 94x |

gaze is built and used on Windows. It compiles and runs elsewhere, with three
differences: the clock prints UTC, the pace glyphs use the plain wall clock
instead of a learned activity profile, and state goes to `$XDG_STATE_HOME/gaze`
or `$HOME/gaze`.

## Install

1. **Get the binary.** Download `gaze-vX.Y.Z-windows-amd64.zip` from
   [Releases](https://github.com/sadirano/gaze/releases) and unzip `gaze.exe`
   (and `gaze-db.exe`, if you want the query index) into a directory on your
   PATH. Or build it, below.
2. **Point your tool at it**, below.
3. **Check it:** `gaze --version` prints the version, and the line appears on the
   tool's next redraw. Run in a terminal with nothing piped in, `gaze` prints its
   help, setup included, rather than waiting for input.

### Building from source

You need [Zig 0.17](https://ziglang.org/download/).

```
zig build -Doptimize=ReleaseFast
```

ReleaseFast is not a preference: process start time is the whole point, and a
Debug build gives most of it back. The binaries land in `zig-out/bin/`
(`gaze.exe` on Windows). They target a baseline CPU, so a copy runs on other
machines; `-Dcpu=native` trades that for the build machine's instructions.

### Claude Code

Add a `statusLine` entry to `~/.claude/settings.json`:

```json
{
  "statusLine": {
    "type": "command",
    "command": "gaze"
  }
}
```

Or skip the copy and give the full path, with **forward slashes**, and quoted
if it contains a space:

```json
{
  "statusLine": {
    "type": "command",
    "command": "\"C:/Program Files/gaze/gaze.exe\""
  }
}
```

Backslashes will not work here. Claude Code runs this command through a shell,
so a JSON `"C:\\path\\to.exe"` arrives as `C:\path\to.exe`, the backslashes are
read as escape characters, and you get `C:pathto.exe: command not found` - which
looks like gaze failing rather than a bad path. Forward slashes work in both
POSIX shells and PowerShell, and Windows accepts them for execution.

Flags go in the same string, e.g. `"command": "gaze --peer-pace"`.

### Antigravity

The same block goes in `~/.gemini/antigravity-cli/settings.json`:

```json
{
  "statusLine": {
    "type": "command",
    "command": "gaze"
  }
}
```

gaze tells the two apart from the payload, so one binary serves both, each
logging quota under its own name.

### Codex

Nothing to set up. Codex has no status line hook, so gaze reads its limits from
the session transcripts Codex already writes (see
[Codex, which is nobody's status line](#codex-which-is-nobodys-status-line));
they show up as the `X` peer once Codex has run.

### With nix

[nix](https://github.com/sadirano/nix) users can register the checkout and let
it keep a copy on PATH:

```
nix gaze <path/to/this/checkout>   # once
x gaze :build                      # ReleaseFast, then nix --sync-bin
```

`:build` ends in `nix --sync-bin`, which installs the `[bin]` export from
`.nix/actions.toml` into `~/.nix/bin`, already on PATH, so the settings entry
above is just `gaze`. Moving the checkout is then one `nix gaze <new path>`.

## Segments

Left to right, each one absent when its data is missing or zero:

- **`(alias) path`** - under a [nix](https://github.com/sadirano/nix) alias
  (`NIX_ALIAS` / `NIX_ALIAS_PATH` in the environment), the alias root collapses
  to its name and only the part below it is spelled out. Otherwise the full
  absolute path.
- **`> model`** - the display name Claude Code sends.
- **`branch clean|*dirty`** - see below.
- **`🦉n`** - opt-in (`--hoot` or `GAZE_HOOT=1`): the unseen count reported by
  `hoot count`. hoot is the author's notifier and is not published yet; without
  it on PATH the segment simply stays hidden, as it does when the count is zero.
- **`stock 1.5d`** - opt-in (`--may` or `GAZE_MAY=1`), right after the quota
  levels: `may badge --who <tool>`, the days of ready work in the author's
  `may` work list against the weekly reset. `+` means some work is unestimated;
  ` short 2.3d` (bold red) means the work runs out before the week does. Polled
  every 60s behind the cache, with a 1.5s deadline from launch through exit.
  The badge's quota report reads existing logs through
  `GAZE_QUOTA_NO_REFRESH=1`, the environment equivalent of `--no-refresh`.
  The segment is hidden when the poll fails or answers `stock ?`.
- **`5h% / 7d%`** - the allowance windows the payload carries, as percentage
  used, with time until reset, red past 80%. Claude Code sends those two;
  Antigravity sends its own buckets and they render the same way. All of them
  are also appended to a quota log; see below. Each level of this tool carries
  a pace glyph: `=` even burn, `-` behind, `+` ahead. Weekly `--` means skipping
  one more 5h window would leave the rest unspendable; weekly `++` means ahead
  by more than a window's worth; 5h `++` means past half and more than 10
  points ahead. "Even" runs on active hours learned from the log, and
  `gaze quota` shows the numbers behind each glyph.
- **`Ag33% X98%`** - how much the OTHER tools have USED, one letter each, so
  free quota elsewhere is a glance rather than a question. See below.
- **`#n%`** - context window used.
- **`@n`** - cached context tokens (`cache_read + cache_creation`), k/M suffixed,
  followed by the prompt cache's time to expiry (`1h0m`) when the payload reports
  caching: yellow under 20% of its lifetime, red under 5%, and `cold` once
  expired. With the hoot badge on, gaze sends one hoot when the cache has
  `--cache-warn` minutes left.
- **`$n`** - session cost, hidden below half a cent so a fresh session shows
  nothing rather than a stuck `$0.00`.
- **`+n/-n`** - lines added and removed this session.
- **`duration`**, **`clock`** - session wall time, and the time of the last redraw.

Text that comes from the payload or the environment has control characters
replaced with `?`, so it can neither break the line nor drive the terminal.

## The expensive answers

Everything above is arithmetic on data already in the payload, except two
things, and they are the entire performance story:

- **is the tree dirty** - means diffing the index against the working tree.
  That work *is* what `git status` costs (~37ms measured). There is no correct
  shortcut.
- **the hoot count**, when turned on - lives in a SQLite db, so reading it means
  spawning `hoot count` (~26ms) or linking SQLite. Linking would be an 11MB
  vendored dependency to save ~25ms on a number that changes maybe once an hour.

Both are therefore **polled on an interval** and cached in the temp dir (git keyed
per repo, the hoot count shared). Between polls they are read from the cache, which is why the typical
render is 7ms. Both can lag by up to their interval - that is the deliberate
trade. A failed poll is cached too, and each spawn has a deadline (1s for git,
0.5s for hoot), so a missing or hung binary costs one attempt per interval and
never stalls the line for long.

The **branch** is not one of these. It is read straight from `.git/HEAD`, which
is a single short file, so it is always current and effectively free.

## Flags

```
--dirty-ttl <seconds>   how often to re-check git      (default 10; 0 = every render)
--no-dirty              never check git; branch alone
--hoot                  show the hoot unseen count (off by default)
--hoot-ttl <seconds>    how often to re-check hoot     (default 10; 0 = every render)
--no-hoot               never check hoot, even with GAZE_HOOT=1
--may                   show may's ready-work stock after the quota levels (off by default)
--may-ttl <seconds>     how often to re-ask may        (default 60; 0 = every render)
--no-may                never ask may, even with GAZE_MAY=1
--cache-warn <minutes>  with hoot on, hoot once when the prompt cache has
                        this long left (default 10; 0 = never)
--no-quota-log          write no quota log at all, including Codex's
--source <name>         file quota samples under this tool's name instead of
                        the one inferred from the payload
--no-peers              do not show how much the other tools have used
--peer-pace             also show each other tool's weekly pace glyph (off by default)
--pace-ttl <seconds>    how often to re-learn pace inputs from the log
                        (default 600; 0 = every render)
--no-pace               drop the pace glyphs
--codex-ttl <seconds>   how often to re-read Codex's transcripts
                        (default 60; 0 = every render)
-h, --help
```

`GAZE_DIRTY_TTL`, `GAZE_HOOT_TTL`, `GAZE_MAY_TTL`, `GAZE_CODEX_TTL`, `GAZE_PACE_TTL`,
`GAZE_CACHE_WARN` and `GAZE_SOURCE` set the same intervals and name; `GAZE_HOOT=1` turns the hoot
badge on, `GAZE_MAY=1` the may badge and `GAZE_PEER_PACE=1` the peer pace glyphs; flags win. Both `--dirty-ttl 5` and `--dirty-ttl=5` are accepted, the
latter because it reads better inside a `settings.json` command string.

Turning the dirty check off (`--no-dirty`) renders in 7.0ms - the same as
leaving it cached, which is the point of the cache.

## The quota log

Run `gaze quota` for a read-only pace report (`--brief` and `--json` are available).

Two settings shape pace, both in the report and in the status line's glyphs:

- `QUOTA_ACTIVE_HOURS=<n>` - hours a day you could spend quota (1-24, default
  24; `gaze quota --hours` overrides it for one report). The busiest `n` hours
  of the activity profile learned from the log count as available, which
  decides whether the rest of the week can still be spent (weekly `--`).
- `QUOTA_PLAN_<TOOL>=<days>d:<pct>` - a weekly target: reach `pct`% by day
  `days`, then pace the rest to the reset (e.g. `QUOTA_PLAN_CODEX=4.5d:90`).

An allowance that does not roll over makes pace matter as much as level - and the
payload only ever carries the level. Each render therefore appends its sample to
`%APPDATA%\sadirano\gaze\quota-<source>.log` (`GAZE_QUOTA_DIR` overrides the
directory).

`<source>` is the tool that sent the payload, so two tools sharing one gaze never
interleave and `ls quota-*.log` says which have ever reported:

| source | recognised by | windows |
|---|---|---|
| `claude` | `rate_limits.{five_hour,seven_day}` | `5h`, `7d` |
| `agy` | a `quota` map of buckets | whatever the buckets are called |
| `codex` | written from Codex's transcripts or by `gaze codex-quota` | `5h`, `7d`, `<bucket>.<window>` |

`--source <name>` (or `GAZE_SOURCE`) overrides the inferred name. A line is a
unix timestamp followed by one field per allowance window, tab separated:

```
1789924544      5h=4@1789942200 7d=47@1790434800
1789925385      gemini-3-pro=27 fast=50@1789939785
```

Each field is `<window>=<used percent>` plus `@<reset unix>` when the payload
said one. Windows keep the payload's own order (Antigravity's, a map, are sorted by
name), a window the payload did not
report is simply absent, and the names are cut to 32 characters of
`[A-Za-z0-9._-]` - so a bucket id can never split a field or put a non-ASCII
byte in the log. Antigravity reports what is *left*; gaze inverts it, so the log
only ever holds what is gone.

`tail -1 quota-claude.log` is therefore the whole current picture for that tool,
with no filtering.

A line is written when any window's percentage or reset moves, and otherwise
once every five minutes for as long as the status line keeps redrawing. A busy
session writes about one line per point; an idle one that keeps redrawing still
writes about 300 lines a day. **Nothing rotates or trims the log** - delete it
when you no longer want the history, or pass `--no-quota-log`, which stops every
write gaze makes there. Dedupe state lives per source in `quota-<source>.state`,
which also serves as the lock that keeps concurrent writers from interleaving.

This costs one small read on the common path and no process spawn. As with every
other segment, failure is silent: an unwritable log costs a gap in the history
and never a status line.

`GAZE_DUMP_PAYLOAD=<path>` overwrites that file with the raw stdin on every
render, which is how a new tool's field names get learned in the first place.
The payload holds your working directory and session details, so keep the dump
out of anything you publish.

**Upgrading:** the pre-source log had positional columns
(`<ts> <5h pct> <5h reset> <7d pct> <7d reset>`) and cannot be appended to in
this shape. The first write after the upgrade renames it to `quota-v1.log`
(never over an existing one) and deletes the old `quota.state`; the per-source
files start fresh.

**Upgrading:** the default directory used to be `%LOCALAPPDATA%\gaze`. gaze
does not move it for you: move its contents to `%APPDATA%\sadirano\gaze` (or
point `GAZE_QUOTA_DIR` at the old one) to keep the history.

## Querying quota history

`gaze-db` builds a disposable SQLite query index from the quota logs:

```
gaze-db sync
gaze-db rows claude --since 1791742480
gaze-db query "select source,count(*) from records group by source"
gaze-db rebuild
```

`rows` emits JSONL, `query` emits TSV, and both sync first. `--stale` allows
either read to use the last compatible index if a sync fails. A sync refuses a
tracked log that was deleted; `gaze-db rebuild` then indexes the logs that
remain. Set `GAZE_QUOTA_DIR` to select the log directory and `GAZE_DB_WAIT_MS`
to change the database busy timeout (default 10000 ms).

## How much the other tools have used

Every source writes `quota-<source>.log`, so the tools' levels already sit on
disk next to each other. gaze renders the ones this session is not:

```
(gaze) src > Opus 5  main clean  61% @3h6m / 53% @139h56m  Ag33% X98%  16:03
```

`C` is Claude Code, `A` Antigravity, `X` CodeX, and the number is **percentage
used**: `X98%` means Codex has 2% left. Within one allowance the fullest window
binds. A tool metering several independent allowances reports its
**least-used** one and names it: `Ag33%` is Antigravity's Gemini tier at 33%
used, `Ac` its third-party one. Reporting the fullest would send work away from
a tool with a free window, which is the whole point of showing it.

One tail read per peer, no spawn. Two honesty rules, because showing a stale
number as a current one is the failure this project refuses:

- **A window past its reset reads as 0%.** The old level certainly ended; what
  was spent since is unknown, so treat it as a floor.
- **Anything older than 30 minutes renders `~98%`**, because the tool has not
  reported since and nobody knows what it did meanwhile.

### Their pace, too

`--peer-pace` (or `GAZE_PEER_PACE=1`) follows each peer's number with the weekly
pace glyph of that allowance, computed from its log by the same evaluator as
this tool's own glyphs:

```
61% @3h6m / 53%= @139h56m  Ag33%- X12%--
```

`X12%--` says Codex's week will reset with quota left over unless work goes
there - worth knowing while working in Claude Code, and more so when it is the
one handing tasks out. The glyph follows the number's honesty rules: none once
the logged week has reset, and after a `~` it is as uncertain as the number (the
peer can only have spent more since, so `-` may overstate how far behind it
is). `gaze quota` shows the numbers behind every glyph.

`--no-peers` turns the segment off.

### Codex, which is nobody's status line

Claude Code and Antigravity hand gaze a payload on every redraw, so their logs
write themselves. Codex does not - and asking it costs a process spawn and a
daemon round trip, which the render path cannot afford.

It does not have to be asked. Codex already records its own limits: every
session rollout under `~/.codex/sessions/<year>/<month>/<day>/rollout-*.jsonl`
carries a `rate_limits` object, at the tail of the file where a positioned read
finds it. So gaze reads the file - the same move as taking the branch from
`.git/HEAD` rather than running `git`.

The sample is filed under the time Codex wrote it, not the time gaze read it,
so a transcript from hours ago renders as hours old (`~`), and it never replaces
a newer line already in the log. It reflects Codex's use on this machine; use of
the same account elsewhere shows up only when this machine's Codex next records
a sample.

The walk is four directory listings and a 64KB read - about 1ms, real next to a
7ms render - so it sits behind `cache.zig` on `--codex-ttl` (default 60s). With
the cache warm the whole peers segment costs about **0.1ms**.

### `gaze codex-quota`: the authoritative refresh

`gaze codex-quota` asks Codex's own app-server for the signed-in account's
limits over JSON-RPC (the
[account/rateLimits/read protocol](https://learn.chatgpt.com/docs/app-server))
and records a sample in `quota-codex.log` through the same writer. It needs only
`codex` on PATH, signed in; it never starts a model turn, and it is never run by
the status line.

```
gaze codex-quota                 one sample, then exit
gaze codex-quota --watch         a sample every five minutes until Ctrl+C
gaze codex-quota --proxy         use a running shared Codex daemon
gaze codex-quota --input r.json  record an already-obtained response
gaze codex-quota --help          every option
```

By default it starts a private stdio app-server and closes it after the read.
These are account-wide limits, not one task's token usage. It prefers
`rateLimitsByLimitId`, keeps additional buckets distinct (as
`<bucket>.<window>`), derives window labels from their durations, and skips
missing percentages. No credentials or account identifiers go into the log. An
unavailable service is an error that leaves the last sample to age; it never
writes a fabricated zero. Nothing installs it as an autostart task.

Run it from your normal user terminal: an agent sandbox may lack access to
Codex's runtime even when it can read project files.

### `gaze codex-reset`: early warning of a Codex reset

Meant for a job every 30 minutes, never the status line. It hoots (warn, tag
`gaze`) once per event and prints the message:

- an unscheduled reset in `quota-codex.log`: a window that was at least 5%
  used reads ~0% (at most 1%) before its previous reading's reset. With no state
  yet, only a drop in the last 24 hours counts; `codex-reset.state` remembers
  the last one reported.
- new topics on community.openai.com whose title mentions a reset, from its
  search JSON for "codex reset". `codex-reset-seen.txt` keeps the last 500
  topic URLs; the first run fills it without hooting.

```
gaze codex-reset                  both checks
gaze codex-reset --no-news        only the log check, no network
gaze codex-reset --input s.json   check a saved search response
gaze codex-reset --help           every option
```

A failed check is reported on stderr and exits 1; the other check still runs.
Both state files are replaced through a `.tmp` file and a rename, and a
search reply over 4 MiB fails the read.

Known limits, accepted:

- **Clock skew.** A log row's time comes from the local clock and the reset
  time from Codex's server, with 120 s of slack. A local clock more than two
  minutes slow can log a scheduled reset just before that slack and hoot it
  as early.
- **One event per row.** When 5h and 7d both drop in the same row, only the
  7d drop is reported; with several drops in one run, only the newest hoots.
- **No lock.** Two overlapping runs can both hoot the same event. With a job
  every 30 minutes that needs one run to outlast the interval.

### Z AI

`gaze zai-quota` (and `gaze quota`'s automatic refresh) reads the GLM coding
plan's usage endpoint. The key comes from the file `GAZE_ZAI_KEY_FILE` names,
else the `ZAI_API_KEY` credential nix stores. Without a key the Z AI bucket is
simply absent.

## Development

```
zig build test         # every unit test plus the Codex and database e2e tests
zig build test-codex   # unit tests plus the Codex protocol tests
```

Neither needs a Codex account or the network. `docs/agent-notes.md` covers the
internals, and `AGENTS.md` the rules for changing them.

Every failure path in gaze degrades to a missing segment rather than an error:
a status line that lies about which branch you are on, or that fails to print,
is worse than one that quietly shows less.

## License

MIT - see [LICENSE](LICENSE).
