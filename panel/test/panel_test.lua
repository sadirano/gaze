-- The quota panel, headless: gaze's log goes in, the numbers it draws come
-- out. The log's shape is gaze's to change and it has changed once already,
-- quietly, which is what this is here to catch - both shapes are read, and a
-- window the sample does not carry reads as "--" rather than as zero.

local fs = filecore
local tmp = ((os.getenv("TEMP") or "."):gsub("\\", "/")) .. ("/han-quota-test-%d-%d"):format(os.time(), math.random(1, 1e6))
assert(fs.mkdir(tmp), "could not make " .. tmp)

local T = { texts = {}, now = 1789925852 }

local function write(path, data)
  local f = assert(io.open(path, "wb"))
  f:write(data)
  f:close()
end

-- The script asks the environment where gaze keeps its logs, so the test
-- answers for it. Everything else still comes from the real environment.
local real_getenv = os.getenv
os.getenv = function(k)
  if k == "GAZE_QUOTA_DIR" then return tmp end
  if k == "GAZE_SOURCE" then return nil end
  return real_getenv(k)
end

han_core = {
  rect = function() end,
  text = function(x, y, w, h, s) T.texts[#T.texts + 1] = s end,
  region = function() end,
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
  args = { "quota" }, name = "quota-test", home = tmp, bundled = bundled,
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

-- Every bundled script at least compiles. They ship as bytes in the exe, so a
-- syntax error in one of them otherwise first shows up at runtime, in a
-- windowed app whose only output is a log file.
for key, src in pairs(bundled) do
  assert(load(src, "=" .. key), "bundled " .. key .. " does not compile")
end

os.getenv = real_getenv
