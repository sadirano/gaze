-- Claude quota: a small draggable panel with the 5-hour and 7-day usage from
-- gaze's quota log, a live countdown to each reset, and what is left to spend.
--
--   han run quota          (or a copy of han.exe named quota.exe)
--
-- Reads %LOCALAPPDATA%\gaze\quota-claude.log (or $GAZE_QUOTA_DIR), one sample
-- a line: a unix timestamp, then one `<window>=<used pct>` field per allowance
-- window, `@<reset unix>` when the payload carried one, tab separated:
--   1789924544  5h=4@1789942200  7d=47@1790434800
-- A window the payload did not report is simply absent from the line.
-- gaze keeps one log per tool that reports to it, which is why the name has
-- "claude" in it; before 2026-09-20 it kept one positional
--   <unix now> <5h pct> <5h resets_at> <7d pct> <7d resets_at>    (-1 = absent)
-- and renamed that file to quota-v1.log when it changed. An older gaze still
-- writing quota.log is read too, in that older shape.
-- gaze logs while Claude Code is active, so an old sample is marked.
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
-- Drag the panel anywhere; the spot is remembered. The eye hides or shows the
-- 7-day row (also remembered). The x closes it.
-- Copy to ~/.han/scripts/quota.lua to change colors, size or thresholds.

local core, text = han.core, han.theme.text

local W = 270
local H_FULL, H_COMPACT = 138, 82 -- compact = the 5h row only (the eye toggles it)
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
local DIR = os.getenv("GAZE_QUOTA_DIR") or ((os.getenv("LOCALAPPDATA") or ".") .. "\\gaze")
local SOURCE = os.getenv("GAZE_SOURCE") or "claude"
local LOG = ("%s\\quota-%s.log"):format(DIR, SOURCE)
local LOG_OLD = DIR .. "\\quota.log" -- a gaze from before the per-tool logs

-- One line of either shape, as the panel's own five numbers, -1 for a window
-- the sample does not carry. A named field is the new shape; anything else is
-- read positionally, which is what the old log held.
local function parse(line)
  local t, rest = line:match("^(%d+)\t(.*)$")
  if not t then return nil end
  local s = { t = tonumber(t), p5 = -1, r5 = -1, p7 = -1, r7 = -1 }
  if rest:find("=", 1, true) then
    for field in rest:gmatch("[^\t]+") do
      local name, pct, reset = field:match("^([%w._-]+)=(%-?[%d.]+)@?(%d*)$")
      if name == "5h" then
        s.p5, s.r5 = tonumber(pct), tonumber(reset) or -1
      elseif name == "7d" then
        s.p7, s.r7 = tonumber(pct), tonumber(reset) or -1
      end
    end
    if s.p5 < 0 and s.p7 < 0 then return nil end
    return s
  end
  local p5, r5, p7, r7 = rest:match("^(%-?[%d.]+)\t(%-?%d+)\t(%-?[%d.]+)\t(%-?%d+)")
  if not p5 then return nil end
  s.p5, s.r5, s.p7, s.r7 = tonumber(p5), tonumber(r5), tonumber(p7), tonumber(r7)
  return s
end

-- The newest samples, oldest first. The log only grows, so read its tail.
local function read_samples()
  local f = io.open(LOG, "rb") or io.open(LOG_OLD, "rb")
  if not f then return {} end
  local size = f:seek("end")
  f:seek("set", math.max(0, size - HISTORY_BYTES))
  local tail = f:read("a")
  f:close()
  local out, skip = {}, size > HISTORY_BYTES -- a mid-file read starts on a partial line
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
  core.text(x, y, 30, 16, label, text.color, 13, text.font, text.weight)
  local bx, bw = x + 34, W - 34 - 20 - 52
  core.rect(bx, y + 2, bw, 12, "#ffffff1f", 4)
  local known = pct and pct >= 0 and resets and resets > now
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
  elseif not resets or resets <= now then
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

local samples = read_samples()
local panel = han.add {
  samples = samples,
  sample = samples[#samples],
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

-- the eye: show or hide the 7-day row, which matters less minute to minute
local eye = {}
function eye:onclick()
  panel.compact = not panel.compact
  han.save(han.name .. ".pos", { x = panel.pos.x, y = panel.pos.y, compact = panel.compact })
end
function eye:onenter() panel.eye_hover = true end
function eye:onleave() panel.eye_hover = false end

function panel:height()
  return self.compact and H_COMPACT or H_FULL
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

  local header = "Claude quota"
  if not s then
    header = "no quota log yet"
  elseif now - s.t > STALE then
    header = "Claude quota - sample " .. short(now - s.t) .. " old"
  end
  core.text(x + 8, y + 4, W - 72, 18, header, "#9aa3ad", 12, text.font, 600)
  han.region(self, "quota.panel", x, y, W, h)

  -- the eye: Windows' icon font (Segoe MDL2 Assets, Windows 10 and 11) has an
  -- eye outline (View, U+E890) and a slashed eye (Hide, U+ED1A)
  local ex, ey = x + W - 54, y + 3
  local glyph = self.compact and "\u{ED1A}" or "\u{E890}"
  core.text(ex, ey, 22, 20, glyph, self.eye_hover and "#ffffff" or "#9aa3ad", 14, "Segoe MDL2 Assets", 400)
  han.region(eye, "quota.eye", ex - 2, ey - 2, 26, 24)

  core.text(x + W - 24, y + 3, 20, 20, "\u{00d7}", self.hover and "#ffffff" or "#9aa3ad", 16, text.font, 600)
  han.region(close, "quota.close", x + W - 26, y + 1, 24, 24)

  if s then
    self.pace5 = pace(self.samples, "p5", "r5", LOOKBACK_5H, now)
    row(x + 10, y + 26, "5h", s.p5, s.r5, now, { pace = self.pace5, per = "h" })
    if not self.compact then
      self.blocks7 = blocks(s, learn_ratio(self.samples), now)
      row(x + 10, y + 80, "7d", s.p7, s.r7, now, { blocks = self.blocks7 })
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
  local fresh = read_samples()
  local newest = fresh[#fresh]
  if not newest or (panel.sample and newest.t == panel.sample.t) then return false end
  panel.samples, panel.sample = fresh, newest
  return true
end)
han.every(1000, function() return true end)
