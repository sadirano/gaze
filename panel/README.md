# Gaze quota panel

The draggable quota panel runs on the installed `han.exe` from your PATH. It
reads gaze's per-source quota logs. For live Codex samples, run
`x gaze :codex-quota-watch`.

| Command | Action |
| --- | --- |
| `x gaze :panel-install` | Install or update `~/.han/scripts/quota.lua`. |
| `x gaze :panel` | Open the detached all-vendor panel as `quota-all`. |
| `x gaze :panel-one` | Open the Claude panel as `quota`. |
| `x gaze :panel-one -- codex` | Open the Codex panel as `quota-codex`. |
| `x gaze :panel-one -- agy` or `x gaze :panel-one -- zai` | Open that vendor using the shared `quota` instance. |
| `x gaze :panel-test` | Run the headless Lua suite and test the installer in a temporary home. |

Drag the title to move the panel. Click the all-vendor title to switch between
the full panel and the compact strip. Hover over a panel to reveal its close
button. Han keeps the saved positions under the same instance names.

The all-vendor panel shows the tools in `GAZE_LINE_SOURCES` (then
`GAZE_SOURCES`), a comma list of `claude`, `codex`, `agy` and `zai`. Unset
shows every tool that has a log.

The installer only writes `quota.lua`. It accepts an earlier gaze install or
a file identical to the source. Add `-- -Force` to the install command to
replace a customized or conflicting copy. To install under a different home,
pass `-- -TargetHome <directory>`.
