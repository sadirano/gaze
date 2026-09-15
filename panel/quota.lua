-- Claude quota: a small draggable panel with the 5-hour and 7-day usage from
-- gaze's quota log, and a live countdown to each reset.
--
--   han run quota          (or a copy of han.exe named quota.exe)
--
-- Reads the newest line of %LOCALAPPDATA%\gaze\quota.log (or $GAZE_QUOTA_DIR):
--   <unix now> <5h pct> <5h resets_at> <7d pct> <7d resets_at>    (-1 = absent)
-- gaze only logs while Claude Code is active, so an old sample is marked.
-- Drag the panel anywhere; the spot is remembered. The x closes it.
--
-- Copy to ~/.han/scripts/quota.lua to change colors, size or thresholds.

local core, text = han.core, han.theme.text

local W, H = 260, 112
local WARN, ALERT = 50, 80  -- % where a bar turns amber / red (50 = don't start a fleet)
local COLORS = { ok = "#2e9e4f", warn = "#d99a1e", alert = "#c23b3b" }
local STALE = 15 * 60       -- seconds: an older sample is marked in the header
local LOG = (os.getenv("GAZE_QUOTA_DIR") or ((os.getenv("LOCALAPPDATA") or ".") .. "\\gaze")) .. "\\quota.log"

-- the log only grows, so read just its tail
local function last_line(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local size = f:seek("end")
  f:seek("set", math.max(0, size - 512))
  local tail = f:read("a")
  f:close()
  local last
  for line in tail:gmatch("[^\r\n]+") do last = line end
  return last
end

local function read_sample()
  local line = last_line(LOG)
  if not line then return nil end
  local t, p5, r5, p7, r7 = line:match("^(%d+)\t(%-?[%d.]+)\t(%-?%d+)\t(%-?[%d.]+)\t(%-?%d+)")
  if not t then return nil end
  return { t = tonumber(t), p5 = tonumber(p5), r5 = tonumber(r5), p7 = tonumber(p7), r7 = tonumber(r7) }
end

local function duration(s)
  s = math.max(0, math.floor(s))
  if s >= 86400 then
    return ("%dd %02dh %02dm"):format(s // 86400, s % 86400 // 3600, s % 3600 // 60)
  end
  return ("%dh %02dm %02ds"):format(s // 3600, s % 3600 // 60, s % 60)
end

local function color_for(pct)
  if pct >= ALERT then return COLORS.alert end
  if pct >= WARN then return COLORS.warn end
  return COLORS.ok
end

-- One usage row: label, bar with a tick at WARN, percentage, countdown under it.
local function row(x, y, label, pct, resets, now)
  core.text(x, y, 30, 16, label, text.color, 13, text.font, text.weight)
  local bx, bw = x + 34, W - 34 - 20 - 52
  core.rect(bx, y + 2, bw, 12, "#ffffff1f", 4)
  local known = pct and pct >= 0 and resets and resets > now
  if known then
    local fill = math.floor(bw * math.min(pct, 100) / 100)
    if fill > 0 then core.rect(bx, y + 2, fill, 12, color_for(pct), 4) end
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
end

local panel = han.add {
  sample = read_sample(),
  pos = han.load(han.name .. ".pos") or {},
  sw = 0,
  sh = 0,
}

local close = { onclick = function() han.quit() end }

-- top-left pixel: the saved spot, or the top-right corner, kept on screen
function panel:place()
  local x = self.pos.x or (self.sw - W - 24)
  local y = self.pos.y or 24
  return math.max(0, math.min(x, self.sw - W)), math.max(0, math.min(y, self.sh - H))
end

function panel:draw(sw, sh)
  self.sw, self.sh = sw, sh
  local x, y = self:place()
  local now, s = os.time(), self.sample
  core.rect(x, y, W, H, self.grab and "#1c2430f2" or "#10141ae6", 8)

  local header = "Claude quota"
  if not s then
    header = "no quota log yet"
  elseif now - s.t > STALE then
    header = "Claude quota - sample " .. duration(now - s.t) .. " old"
  end
  core.text(x + 8, y + 4, W - 40, 18, header, "#9aa3ad", 12, text.font, 600)
  han.region(self, "quota.panel", x, y, W, H)

  core.text(x + W - 24, y + 3, 20, 20, "\u{00d7}", self.hover and "#ffffff" or "#9aa3ad", 16, text.font, 600)
  han.region(close, "quota.close", x + W - 26, y + 1, 24, 24)

  if s then
    row(x + 10, y + 28, "5h", s.p5, s.r5, now)
    row(x + 10, y + 70, "7d", s.p7, s.r7, now)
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
  han.save(han.name .. ".pos", self.pos)
end

function panel:oncancel() self.grab = nil end
function panel:onenter() self.hover = true end
function panel:onleave() self.hover = false end

-- a new sample every few seconds; the countdowns redraw every second
han.every(5000, function()
  local s = read_sample()
  local changed = s ~= nil and (panel.sample == nil or s.t ~= panel.sample.t)
  if s then panel.sample = s end
  return changed
end)
han.every(1000, function() return true end)
