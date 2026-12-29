-- A draggable panel for any gaze source and its named allowance windows.
--
--   han run quota                        Claude (the default)
--   han run --name quota-codex quota codex
--   han run --name quota-agy quota agy
--   han run --name quota-all quota all   every source, one compact row each
--
-- Reads %APPDATA%\sadirano\gaze\quota-<source>.log (or $GAZE_QUOTA_DIR), one sample
-- a line: a unix timestamp, then one `<window>=<used pct>` field per allowance
-- window, `@<reset unix>` when the payload carried one, tab separated:
--   1789924544  5h=4@1789942200  7d=47@1790434800
-- A window the payload did not report is simply absent from the line.
-- `!obs=<unix>` dates a reading gaze carried over: age counts from there.
-- gaze keeps one log per tool that reports to it, which is why the name has
-- "claude" in it; before 2026-09-20 it kept one positional
--   <unix now> <5h pct> <5h resets_at> <7d pct> <7d resets_at>    (-1 = absent)
-- and renamed that file to quota-v1.log when it changed. An older gaze still
-- writing quota.log is read too, in that older shape.
-- Old samples are marked. A missing reset does not hide a known percentage.
--
-- 5h pace: the change across this window's recent samples, projected to the
-- reset. A faint segment and a white tick show where it lands; a red cap means
-- it runs out before the reset.
--
-- The 7-day row is not a rate. Weekly usage can only be spent through 5-hour
-- blocks - a full block is worth about a tenth of the week - so the question
-- worth answering is how many blocks are left before the weekly reset against
-- how many it would take to reach 100%. Falling short wastes allowance: the
-- stretch of the bar no block can reach is painted faint red.
--
-- Claude alone gets the estimates below. Other providers' allowance windows
-- do not imply Claude's block-to-week relationship.
-- The eye toggles the first row versus every window. The x closes the panel.
-- Copy to ~/.han/scripts/quota.lua to change colors, size or thresholds.

local core, text = han.core, han.theme.text

local W = 340
local ROW_HEIGHT = 72
local WARN, ALERT = 50, 80  -- % where a bar turns amber / red (50 = don't start a fleet)
local COLORS = { ok = "#2e9e4f", warn = "#d99a1e", alert = "#c23b3b" }
local STALE = 15 * 60       -- seconds: an older sample is marked in the header
local HISTORY_BYTES = 64 * 1024
local LOOKBACK_5H = 60 * 60 -- burn rate from the last hour of this window's samples
local MIN_SPAN = 10 * 60    -- less history than this is too noisy to project
local BLOCK = 5 * 3600      -- one 5h window
local RATIO, RATIO_MIN, RATIO_MAX = 0.10, 0.02, 0.5 -- weekly points per 5h point
local MIN_LEARN = 10        -- 5h points of movement before the log beats RATIO
local USABLE = 0.5          -- nobody spends every block (sleep, meetings), so
                            -- needing more than this share of them is tight
local DIR = os.getenv("GAZE_QUOTA_DIR") or ((os.getenv("APPDATA") or ".") .. "\\sadirano\\gaze")
local SOURCE = core.args[2] or os.getenv("GAZE_SOURCE") or "claude"
assert(SOURCE:match("^[%w._-]+$") and #SOURCE <= 32, "invalid quota source")
local TITLES = { claude = "Claude", codex = "Codex", agy = "Antigravity", zai = "Z AI", all = "All" }
local TITLE = TITLES[SOURCE] or SOURCE
local ALL = SOURCE == "all"
local VENDORS = { "claude", "codex", "agy", "zai" } -- the order `quota all` shows
local VENDOR_HEIGHT = 54
local LOG_OLD = DIR .. "\\quota.log" -- a gaze from before the per-tool logs

-- Keep all named windows, plus the legacy fields used by Claude's estimates.
local function parse(line)
  local t, rest = line:match("^(%d+)\t(.*)$")
  if not t then return nil end
  local s = { t = tonumber(t), p5 = -1, r5 = -1, p7 = -1, r7 = -1, windows = {} }
  if rest:find("=", 1, true) then
    s.obs = tonumber(rest:match("!obs=(%d+)"))
    for field in rest:gmatch("[^\t]+") do
      local name, pct, reset = field:match("^([%w._-]+)=(%-?[%d.]+)@?(%d*)$")
      pct, reset = tonumber(pct), tonumber(reset) or -1
      if name and pct and pct >= 0 and pct <= 100 then
        s.windows[#s.windows + 1] = { name = name, pct = pct, reset = reset }
        if name == "5h" then s.p5, s.r5 = pct, reset end
        if name == "7d" then s.p7, s.r7 = pct, reset end
      end
    end
    if #s.windows == 0 then return nil end
    return s
  end
  local p5, r5, p7, r7 = rest:match("^(%-?[%d.]+)\t(%-?%d+)\t(%-?[%d.]+)\t(%-?%d+)")
  if not p5 then return nil end
  s.p5, s.r5, s.p7, s.r7 = tonumber(p5), tonumber(r5), tonumber(p7), tonumber(r7)
  s.windows = { { name = "5h", pct = s.p5, reset = s.r5 }, { name = "7d", pct = s.p7, reset = s.r7 } }
  return s
end

-- The newest samples, oldest first. The log only grows, so read its tail.
local function read_samples(source, bytes)
  -- Only Claude ever owned the legacy log. Falling back for another source
  -- would put Claude's usage under a Codex or Antigravity heading.
  local f = io.open(("%s\\quota-%s.log"):format(DIR, source), "rb") or (source == "claude" and io.open(LOG_OLD, "rb"))
  if not f then return {} end
  local size = f:seek("end")
  f:seek("set", math.max(0, size - bytes))
  local tail = f:read("a")
  f:close()
  local out, skip = {}, size > bytes -- a mid-file read starts on a partial line
  for line in tail:gmatch("[^\r\n]+") do
    if skip then
      skip = false
    else
      local s = parse(line)
      if s then out[#out + 1] = s end
    end
  end
  return out
end

-- Burn rate for one window, in points per second, from the recent samples that
-- belong to the same window (same reset time), projected to that reset.
-- Returns nil with nothing to say, { measuring = true } with too little history,
-- or { rate, projected, full_in } (full_in only when 100% comes before the reset).
local function pace(samples, pk, rk, lookback, now)
  local last = samples[#samples]
  if not last or last[pk] < 0 or last[rk] <= now then return nil end
  local first
  for i = #samples, 1, -1 do
    local s = samples[i]
    if s[pk] < 0 or math.abs(s[rk] - last[rk]) > 300 or last.t - s.t > lookback then break end
    first = s
  end
  if not first or last.t - first.t < MIN_SPAN then return { measuring = true } end
  local rate = (last[pk] - first[pk]) / (last.t - first.t)
  local p = { rate = rate, projected = last[pk] + rate * (last[rk] - last.t) }
  if rate > 0 then
    local full_at = last.t + (100 - last[pk]) / rate
    if full_at < last[rk] then p.full_in = full_at - now end
  end
  return p
end

-- Weekly points per 5-hour point, learned from the log: how far the 7d figure
-- moved while the 5h figure moved, summed over the samples. A 5h reset breaks
-- the run, so those steps are skipped. A full block is 100 5h points, so one
-- block costs 100 * ratio of the week - about 10.
local function learn_ratio(samples)
  local d5, d7 = 0, 0
  for i = 2, #samples do
    local a, b = samples[i - 1], samples[i]
    if a.p5 >= 0 and a.p7 >= 0 and b.p5 > a.p5 and b.p7 >= a.p7 and math.abs(a.r5 - b.r5) <= 300 then
      d5, d7 = d5 + (b.p5 - a.p5), d7 + (b.p7 - a.p7)
    end
  end
  if d5 < MIN_LEARN or d7 <= 0 then return RATIO end
  return math.max(RATIO_MIN, math.min(RATIO_MAX, d7 / d5))
end

-- The 5-hour blocks left before the weekly reset against the blocks it would
-- take to spend the rest of the weekly allowance. Both counts include what is
-- left of the block running now, plus one for the weekly 5h reset - atypical,
-- so it is headroom rather than a block to plan on.
local function blocks(s, ratio, now)
  if not s or s.p7 < 0 or not s.r7 or s.r7 <= now then return nil end
  local per_block = 100 * ratio
  local left = 1
  if s.r5 and s.r5 > now then
    left = left + math.floor((s.r7 - s.r5) / BLOCK) + (100 - math.max(s.p5, 0)) / 100
  else
    left = left + math.floor((s.r7 - now) / BLOCK)
  end
  local b = {
    ratio = ratio,
    left = left,
    needed = (100 - s.p7) / per_block,
    reach = math.min(100, s.p7 + left * per_block), -- the most the week can reach
  }
  b.state = (b.needed > b.left and "short") or (b.needed > b.left * USABLE and "tight") or "ok"
  return b
end

-- Underuse is what this says out loud; spending it all is the good outcome.
local function blocks_line(b)
  local need, left = math.ceil(b.needed - 0.001), math.floor(b.left)
  if need <= 0 then return "the weekly allowance is spent", "#9aa3ad" end
  if b.state == "short" then
    return ("need %d of %d blocks - %d%% goes unused"):format(need, left, math.floor(100 - b.reach + 0.5)), "#ff8a80"
  elseif b.state == "tight" then
    return ("need %d of %d blocks - little slack"):format(need, left), COLORS.warn
  end
  return ("need %d of %d blocks"):format(need, left), "#9aa3ad"
end

local function duration(s)
  s = math.max(0, math.floor(s))
  if s >= 86400 then
    return ("%dd %02dh %02dm"):format(s // 86400, s % 86400 // 3600, s % 3600 // 60)
  end
  return ("%dh %02dm %02ds"):format(s // 3600, s % 3600 // 60, s % 60)
end

local function short(s)
  s = math.max(0, math.floor(s))
  if s >= 86400 then return ("%dd %02dh"):format(s // 86400, s % 86400 // 3600) end
  if s >= 3600 then return ("%dh %02dm"):format(s // 3600, s % 3600 // 60) end
  return ("%dm"):format(s // 60)
end

local function color_for(pct)
  if pct >= ALERT then return COLORS.alert end
  if pct >= WARN then return COLORS.warn end
  return COLORS.ok
end

-- One usage row: label, bar (fill, what lies ahead, tick at WARN), percentage,
-- then the countdown and a footer line. `opts` carries either the 5h pace
-- (`pace` plus `per` for its wording) or the 7d block count (`blocks`).
local function row(x, y, label, pct, resets, now, opts)
  local p, b = opts.pace, opts.blocks
  core.text(x, y, W - 20, 16, label, text.color, 13, text.font, text.weight)
  y = y + 18
  local bx, bw = x, W - 20 - 52
  core.rect(bx, y + 2, bw, 12, "#ffffff1f", 4)
  local known = pct and pct >= 0 and (not resets or resets < 0 or resets > now)
  if known then
    local fill = math.floor(bw * math.min(pct, 100) / 100)
    -- ahead of the fill: where the pace lands (5h), or the furthest the blocks
    -- left can reach (7d)
    local to = b and b.reach or (p and p.rate and p.rate > 0 and p.projected)
    if to then
      local tx = math.floor(bw * math.min(to, 100) / 100)
      if tx > fill then
        core.rect(bx + fill, y + 2, tx - fill, 12, (b and COLORS.ok or color_for(to)) .. "55", 4)
      end
      -- what no block can reach any more is allowance that will be wasted
      if b and to < 100 then core.rect(bx + tx, y + 2, bw - tx, 12, COLORS.alert .. "44", 4) end
    end
    if fill > 0 then core.rect(bx, y + 2, fill, 12, color_for(pct), 4) end
    if b then
      core.rect(bx + math.floor(bw * math.min(b.reach, 100) / 100) - 1, y + 1, 2, 14, "#ffffffcc")
    elseif p and p.projected and p.rate > 0 then
      if p.projected >= 100 then
        core.rect(bx + bw - 3, y, 3, 16, COLORS.alert) -- runs out before the reset
      else
        core.rect(bx + math.floor(bw * p.projected / 100) - 1, y + 1, 2, 14, "#ffffffcc")
      end
    end
  end
  core.rect(bx + math.floor(bw * WARN / 100), y, 2, 16, "#ffffff80")
  core.text(bx + bw + 4, y, 48, 16, known and ("%d%%"):format(math.floor(pct + 0.5)) or "--",
    text.color, 13, text.font, text.weight)

  local note
  if not pct or pct < 0 then
    note = "no usage yet in this window"
  elseif not resets or resets < 0 then
    note = "reset time not reported"
  elseif resets <= now then
    note = "reset - waiting for a new sample"
  else
    note = "resets in " .. duration(resets - now)
  end
  core.text(bx, y + 16, bw, 16, note, "#c8ccd2", 12, text.font, 400)

  if not known then return end
  local line, color
  if b then
    line, color = blocks_line(b)
  elseif p then
    color = "#9aa3ad"
    if p.measuring then
      line = "measuring pace..."
    elseif p.rate <= 0 then
      line = "pace: flat"
    elseif p.full_in then
      line, color = "full in " .. short(p.full_in) .. " at this pace", "#ff8a80"
    else
      line = ("at reset ~%d%%  (+%d%%/%s)"):format(math.floor(p.projected + 0.5),
        math.floor(p.rate * 3600 + 0.5), opts.per or "h")
    end
  end
  if line then core.text(x, y + 32, W - 20, 16, line, color, 12, text.font, 600) end
end

-- One vendor's 5h or weekly window in `quota all`: label, bar, percentage and
-- the time to its reset. A passed reset means the window is empty again.
local function cell(x, y, label, window, now)
  local bx, bw = x + 24, 88
  core.text(x, y, 24, 16, label, "#9aa3ad", 12, text.font, 600)
  core.rect(bx, y + 3, bw, 10, "#ffffff1f", 3)
  if not window then
    core.text(bx + bw + 4, y, 40, 16, "--", text.color, 12, text.font, text.weight)
    return
  end
  local passed = window.reset >= 0 and window.reset <= now
  local pct = passed and 0 or window.pct
  local fill = math.floor(bw * pct / 100)
  if fill > 0 then core.rect(bx, y + 3, fill, 10, color_for(pct), 3) end
  core.text(bx + bw + 4, y, 40, 16, ("%d%%"):format(math.floor(pct + 0.5)), text.color, 12, text.font, text.weight)
  local note = passed and "has reset" or window.reset >= 0 and "resets in " .. short(window.reset - now)
    or "no reset time"
  core.text(bx, y + 15, 134, 16, note, "#c8ccd2", 11, text.font, 400)
end

-- How long ago the reading was last confirmed, not just written.
local function age(s, now) return now - math.min(s.obs or s.t, s.t) end

local function vendor_row(x, y, vendor, now)
  local s, short_window, weekly = vendor.sample, nil, nil
  for _, w in ipairs(s.windows) do
    if not short_window and w.name:match("5h$") then short_window = w end
    if not weekly and (w.name:match("7d$") or w.name:match("weekly$")) then weekly = w end
  end
  local name = TITLES[vendor.source]
  if age(s, now) > STALE then name = name .. " - " .. short(age(s, now)) .. " old" end
  core.text(x, y, W - 20, 16, name, text.color, 13, text.font, text.weight)
  cell(x, y + 18, "5h", short_window, now)
  cell(x + 164, y + 18, "wk", weekly, now)
end

-- Every vendor gaze has a log for; one never sampled is left out.
local function read_vendors()
  local out = {}
  for _, source in ipairs(VENDORS) do
    local got = read_samples(source, 4096)
    if #got > 0 then out[#out + 1] = { source = source, sample = got[#got] } end
  end
  return out
end

local samples = ALL and {} or read_samples(SOURCE, HISTORY_BYTES)
local panel = han.add {
  samples = samples,
  sample = samples[#samples],
  vendors = ALL and read_vendors() or nil,
  -- exposed for tests and for anyone extending the script
  pace = pace,
  blocks = blocks,
  learn_ratio = learn_ratio,
  pos = han.load(han.name .. ".pos") or {},
  sw = 0,
  sh = 0,
}

local close = { onclick = function() han.quit() end }

panel.compact = panel.pos.compact == true

-- the eye: show the first window alone, or every window
local eye = {}
function eye:onclick()
  panel.compact = not panel.compact
  han.save(han.name .. ".pos", { x = panel.pos.x, y = panel.pos.y, compact = panel.compact })
end
function eye:onenter() panel.eye_hover = true end
function eye:onleave() panel.eye_hover = false end

function panel:height()
  if ALL then return 30 + VENDOR_HEIGHT * math.max(1, #self.vendors) end
  return 30 + ROW_HEIGHT * (self.compact and 1 or #self:windows())
end

function panel:windows()
  if SOURCE == "claude" then
    local s = self.sample or {}
    local windows = { { name = "5h", pct = s.p5 or -1, reset = s.r5 or -1 },
      { name = "7d", pct = s.p7 or -1, reset = s.r7 or -1 } }
    for _, window in ipairs(s.windows or {}) do
      if window.name ~= "5h" and window.name ~= "7d" then windows[#windows + 1] = window end
    end
    return windows
  end
  return self.sample and self.sample.windows or {}
end

-- top-left pixel: the saved spot, or the top-right corner, kept on screen
function panel:place()
  local x = self.pos.x or (self.sw - W - 24)
  local y = self.pos.y or 24
  return math.max(0, math.min(x, self.sw - W)), math.max(0, math.min(y, self.sh - self:height()))
end

function panel:draw(sw, sh)
  self.sw, self.sh = sw, sh
  local x, y = self:place()
  local now, s = os.time(), self.sample
  local h = self:height()
  core.rect(x, y, W, h, self.grab and "#1c2430f2" or "#10141ae6", 8)

  local header = TITLE .. " quota"
  if ALL and #self.vendors > 0 then
    header = "Quota"
  elseif not s then
    header = "no quota log yet"
  elseif age(s, now) > STALE then
    header = TITLE .. " quota - sample " .. short(age(s, now)) .. " old"
  end
  core.text(x + 8, y + 4, W - 72, 18, header, "#9aa3ad", 12, text.font, 600)
  han.region(self, "quota.panel", x, y, W, h)

  -- the eye: Windows' icon font (Segoe MDL2 Assets, Windows 10 and 11) has an
  -- eye outline (View, U+E890) and a slashed eye (Hide, U+ED1A)
  if not ALL then
    local ex, ey = x + W - 54, y + 3
    local glyph = self.compact and "\u{ED1A}" or "\u{E890}"
    core.text(ex, ey, 22, 20, glyph, self.eye_hover and "#ffffff" or "#9aa3ad", 14, "Segoe MDL2 Assets", 400)
    han.region(eye, "quota.eye", ex - 2, ey - 2, 26, 24)
  end

  core.text(x + W - 24, y + 3, 20, 20, "\u{00d7}", self.hover and "#ffffff" or "#9aa3ad", 16, text.font, 600)
  han.region(close, "quota.close", x + W - 26, y + 1, 24, 24)

  if ALL then
    for i, vendor in ipairs(self.vendors) do
      vendor_row(x + 10, y + 26 + (i - 1) * VENDOR_HEIGHT, vendor, now)
    end
  elseif s then
    for i, window in ipairs(self:windows()) do
      if self.compact and i > 1 then break end
      local opts = {}
      -- Claude's block-to-week estimate is a provider-specific assumption.
      -- Other providers get their reported values, not a guessed conversion.
      if SOURCE == "claude" and window.name == "5h" then
        opts.pace = pace(self.samples, "p5", "r5", LOOKBACK_5H, now)
      elseif SOURCE == "claude" and window.name == "7d" then
        opts.blocks = blocks(s, learn_ratio(self.samples), now)
      end
      row(x + 10, y + 26 + (i - 1) * ROW_HEIGHT, window.name, window.pct, window.reset, now, opts)
    end
  end
end

function panel:ondown(mx, my)
  local x, y = self:place()
  self.grab = { dx = mx - x, dy = my - y }
end

function panel:ondrag(mx, my)
  if self.grab then self.pos = { x = mx - self.grab.dx, y = my - self.grab.dy } end
end

function panel:onup()
  if not self.grab then return end
  self.grab = nil
  local x, y = self:place()
  self.pos = { x = x, y = y }
  han.save(han.name .. ".pos", { x = x, y = y, compact = self.compact })
end

function panel:oncancel() self.grab = nil end
function panel:onenter() self.hover = true end
function panel:onleave() self.hover = false end

-- new samples every few seconds; countdowns and pace redraw every second
han.every(5000, function()
  if ALL then
    panel.vendors = read_vendors()
    return true
  end
  local fresh = read_samples(SOURCE, HISTORY_BYTES)
  local newest = fresh[#fresh]
  -- A collector may publish two changed samples in the same second.
  if not newest then return false end
  panel.samples, panel.sample = fresh, newest
  return true
end)
han.every(1000, function() return true end)
