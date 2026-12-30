-- The quota panel, headless: gaze's log goes in, the numbers it draws come
-- out. The log's shape is gaze's to change and it has changed once already,
-- quietly, which is what this is here to catch - both shapes are read, and a
-- window the sample does not carry reads as "--" rather than as zero.

local fs = filecore
local tmp = testdir .. ("/han-quota-test-%d-%d"):format(os.time(), math.random(1, 1e6))
assert(fs.mkdir(tmp), "could not make " .. tmp)

local T = { texts = {}, now = 1789925852 }
local real_time = os.time
os.time = function() return T.now end

local function write(path, data)
  local f = assert(io.open(path, "wb"))
  f:write(data)
  f:close()
end

-- The script asks the environment where gaze keeps its logs, so the test
-- answers for it. Everything else still comes from the real environment.
local real_getenv = os.getenv
os.getenv = function(k)
  if k == "GAZE_QUOTA_DIR" then return not T.appdata and tmp or nil end
  if k == "APPDATA" and T.appdata then return T.appdata end
  if k == "GAZE_SOURCE" then return T.source end
  if k == "GAZE_LINE_SOURCES" then return T.line_sources end
  if k == "GAZE_SOURCES" then return T.sources end
  return real_getenv(k)
end

han_core = {
  rect = function(x, y, w, h, color) T.rects = T.rects or {}; T.rects[#T.rects + 1] = color end,
  text = function(x, y, w, h, s) T.texts[#T.texts + 1] = s end,
  region = function(id, x, y, w, h) T.regions = T.regions or {}; T.regions[id] = { x = x, y = y, w = w, h = h } end,
  screen = function() return 1920, 1080 end,
  origin = function() return 0, 0 end,
  monitors = function()
    return { { x = 0, y = 0, w = 1920, h = 1080, wx = 0, wy = 0, ww = 1920, wh = 1040, primary = true } }
  end,
  measure = function(s) return #s * 7, 16 end,
  now = function() return T.now * 1000 end,
  wake = function() end,
  log = function(m) T.logged = m end,
  quit = function() T.quit = true end,
  dir = fs.dir, replace = fs.replace, mkdir = fs.mkdir,
  args = { testroot .. "/../quota.lua" }, name = "quota-test", home = tmp, bundled = bundled,
}

-- Load the script fresh against whatever is in the log right now.
local function start()
  package.loaded["han"], package.loaded["han.theme"] = nil, nil
  han, T.texts = nil, {}
  assert(load(boot, "=boot"))()
  han._render()
end

local function drew(s)
  for _, t in ipairs(T.texts) do
    if t == s then return true end
  end
  return false
end

local function shown()
  return table.concat(T.texts, " | ")
end

-- gaze's per-tool log: a timestamp, then one named field per window
write(tmp .. "/quota-claude.log", table.concat({
  "1789925390\t5h=20@1789942200\t7d=49@1790434800",
  "1789925807\t5h=27@1789942200\t7d=49@1790434800",
  "1789925852\t5h=29@1789942200\t7d=50@1790434800",
}, "\n") .. "\n")
start()
assert(drew("29%"), "the newest five-hour figure is the one drawn: " .. shown())
assert(drew("50%"), "and the seven-day one beside it: " .. shown())

-- a window the payload did not report is absent from the line, not zero
write(tmp .. "/quota-claude.log", "1789925852\t5h=29@1789942200\n")
start()
assert(drew("29%"), "the window that was reported still draws")
assert(drew("--"), "the one that was not says so rather than reading as 0%: " .. shown())

-- an older gaze, still writing one positional log for Claude alone
assert(os.remove(tmp .. "/quota-claude.log"))
write(tmp .. "/quota.log", "1789925852\t29\t1789942200\t50\t1790434800\n")
start()
assert(drew("29%"), "the old shape is still read: " .. shown())
assert(drew("50%"), "both windows of it")

-- and nothing at all is not a crash
assert(os.remove(tmp .. "/quota.log"))
start()
assert(drew("no quota log yet"), "with no log the header says exactly that: " .. shown())
assert(not drew("0%"), "and nothing pretends the windows are empty: " .. shown())

-- Arbitrary buckets must survive parsing and have room for their whole name.
T.source = "agy"
write(tmp .. "/quota-agy.log", "1789925852\tgemini-3-pro=27\tfast=50@1789942200\tthird=0\n")
start()
assert(drew("Antigravity quota"), shown())
assert(drew("gemini-3-pro") and drew("fast") and drew("third"), shown())
assert(drew("27%") and drew("50%") and drew("0%"), shown())
assert(drew("reset time not reported"), "missing reset must not hide known usage: " .. shown())

T.source = "codex"
write(tmp .. "/quota.log", "1789925852\t99\t1789942200\t98\t1790434800\n")
start()
assert(drew("no quota log yet") and not drew("99%"), "never borrow another provider's legacy log")
write(tmp .. "/quota-codex.log", "1789925852\t5h=19@1789943916\t7d=3@1790530716\textra.15m=42\n")
start()
assert(drew("Codex quota") and drew("19%") and drew("3%") and drew("extra.15m"), shown())
assert(not shown():find("blocks"), "Claude's weekly conversion does not apply to Codex")

-- A malformed sibling does not hide valid buckets or masquerade as zero.
write(tmp .. "/quota-codex.log", "1789925852\tbroken=...\tover=101\tnegative=-2\tvalid=12\n")
start()
assert(drew("valid") and drew("12%") and not drew("broken") and not drew("101%"), shown())

T.now = T.now + 1000
start()
assert(shown():find("sample 16m old", 1, true), "old samples are marked: " .. shown())

-- `quota all`: one row per vendor with a log, each window under its own name.
T.source = "all"
T.now = 1789925852
write(tmp .. "/quota-claude.log", "1789925852\t5h=21@1789942200\t7d=51@1790434800\n")
write(tmp .. "/quota-codex.log", "1789925852\t5h=99@1789925000\t7d=15@1790530716\n")
write(tmp .. "/quota-agy.log", "1789925852\tgemini-5h=33@1789942200\tgemini-weekly=62@1790434800\t!obs=1789918652\n")
start()
assert(drew("Claude") and drew("21%") and drew("51%"), shown())
assert(drew("Codex") and drew("15%"), shown())
assert(drew("0%") and drew("has reset") and not drew("99%"), "a passed reset is an empty window: " .. shown())
assert(drew("33%") and drew("62%"), "agy's own window names are found: " .. shown())
assert(drew("Antigravity - 2h 00m old"), "a carried reading is dated by !obs: " .. shown())
-- A click on the title minimizes to one short strip with the fuller live
-- window per vendor; a click on the strip brings the panel back.
local function find(id) return assert(T.regions[id], "no region " .. id) end
local function redraw()
  T.texts, T.regions, T.rects = {}, {}, {}
  han._render()
end
local function press(id, dx)
  local r = find(id)
  local x, y = r.x + r.w - 40, r.y + 10
  han._event(id, "down", x, y)
  if dx then han._event(id, "drag", x + dx, y) end
  han._event(id, "up", x + (dx or 0), y)
  redraw()
end
han.save("quota-test.pos", { x = 700, y = 40, compact = false })
start()
local full = find("quota.panel")
assert(drew("Claude") and not drew("\u{00d7}"), "no x until the pointer is on the panel: " .. shown())
for _, id in ipairs { "quota.panel", "quota.title", "quota.close" } do
  han._event(id, "enter")
  redraw()
  assert(drew("\u{00d7}"), "the x shows over " .. id)
  assert(T.rects[1] == "#10141aff", "solid under the pointer: " .. T.rects[1])
  han._event(id, "leave")
  redraw()
  assert(not drew("\u{00d7}"), "and goes after leaving " .. id)
  assert(T.rects[1] == "#10141a99", "faded when idle: " .. T.rects[1])
end
press("quota.title")
local strip = find("quota.panel")
assert(strip.h == 26 and strip.w < full.w and strip.x + strip.w == full.x + full.w, "a strip on the same right edge")
assert(drew("C 51%") and drew("X 15%") and drew("A ~62%") and not drew("Claude"), shown())
press("quota.title", -100)
assert(find("quota.panel").x == strip.x - 100 and drew("C 51%"), "a drag moves the strip and does not open it")
start()
assert(drew("C 51%") and find("quota.panel").x == strip.x - 100, "both survive a restart")
press("quota.title", 2)
assert(drew("Claude") and find("quota.panel").x == full.x - 100, "a shaky click still opens the panel, where it now belongs")
os.remove(tmp .. "/.han/state/quota-test.pos.lua")
start()
assert(not shown():find("Z AI", 1, true), "a vendor with no log is left out: " .. shown())
write(tmp .. "/quota-zai.log", "1789925852\tzai-5h=0\tzai-7d=100@1790434800\n")
start()
assert(drew("Z AI") and drew("no reset time") and drew("100%"), shown())
T.line_sources, T.sources = " Claude, agy ,codex", "zai"
start()
assert(drew("Claude") and drew("Codex") and shown():find("Antigravity", 1, true) and not drew("Z AI"), "GAZE_LINE_SOURCES filters: " .. shown())
T.line_sources = nil
start()
assert(drew("Z AI") and not drew("Claude"), "GAZE_SOURCES is the fallback: " .. shown())
for _, raw in ipairs { "", "auto", "claude,gpt" } do
  T.line_sources = raw
  start()
  assert(drew("Z AI") and drew("Claude"), "all vendors for '" .. raw .. "': " .. shown())
end
T.line_sources, T.sources = nil, nil
for _, s in ipairs { "claude", "codex", "agy", "zai" } do assert(os.remove(tmp .. "/quota-" .. s .. ".log")) end
os.remove(tmp .. "/quota.log")
start()
assert(drew("no quota log yet"), shown())

-- Without GAZE_QUOTA_DIR the logs are where gaze keeps them.
T.source, T.appdata = "claude", tmp
fs.mkdir(tmp .. "/sadirano")
fs.mkdir(tmp .. "/sadirano/gaze")
write(tmp .. "/sadirano/gaze/quota-claude.log", "1789925852\t5h=44@1789942200\n")
start()
assert(drew("44%"), "gaze's own default folder is read: " .. shown())
T.appdata = nil

-- Every bundled script at least compiles. They ship as bytes in the exe, so a
-- syntax error in one of them otherwise first shows up at runtime, in a
-- windowed app whose only output is a log file.
for key, src in pairs(bundled) do
  assert(load(src, "=" .. key), "bundled " .. key .. " does not compile")
end

-- Saved state replaces the prior version and leaves no staging file behind.
local state_path = tmp .. "/.han/state/quota-atomic.lua"
han.save("quota-atomic", { count = 1, label = "first" })
han.save("quota-atomic", { count = 2, label = "second" })
local saved = assert(han.load("quota-atomic"))
assert(saved.count == 2 and saved.label == "second")
assert(not io.open(state_path .. ".tmp", "rb"), "successful save left a temp file")

local real_replace = han.core.replace
han.core.replace = function() return nil, "replace blocked" end
local ok, err = pcall(han.save, "quota-atomic", { count = 3 })
han.core.replace = real_replace
assert(not ok and err:find("replace blocked", 1, true), "replace failure must surface")
assert(han.load("quota-atomic").count == 2, "replace failure lost the previous state")
assert(not io.open(state_path .. ".tmp", "rb"), "failed save left a temp file")
assert(os.remove(state_path))

os.getenv = real_getenv
os.time = real_time
