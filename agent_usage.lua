-- Agent Usage: a floating dashboard of your Claude, Codex and Cursor
-- subscription limits. Loaded from init.lua with require("agent_usage").
--
-- Run "Agent Usage" from the command palette. The dashboard asks Codex every
-- 15 seconds and Claude at most once a minute, and redraws when the pane
-- changes size, so it fits a phone as well as a Mac. r refreshes at once; any
-- other key closes it.
--
-- Claude: asks Anthropic's usage endpoint, with the sign-in that Claude Code
--         keeps in the macOS keychain. The token goes only to api.anthropic.com.
--         The request names itself as the Claude Code CLI, because Anthropic
--         reports limit resets only to Claude Code.
-- Cursor: asks cursor.com's usage summary, with the sign-in that the Cursor app
--         keeps in its own settings database. Newer versions of Cursor encrypt
--         it with a key in the macOS keychain. The token goes only to
--         cursor.com. Cursor is left out when it has never been set up here.
-- Codex:  asks Codex's own local app server (`codex app-server`), which uses
--         Codex's sign-in. If that fails, it falls back to the last report in
--         Codex's session logs under ~/.codex/sessions.

local HOME = os.getenv("HOME")
local CACHE_DIR = HOME .. "/.cache/rex"
local FRAME = CACHE_DIR .. "/agent-usage.ansi"

-- Time -----------------------------------------------------------------------

local function utc_offset()
  local now = os.time()
  return os.difftime(os.time(os.date("*t", now)), os.time(os.date("!*t", now)))
end

-- "2026-12-25T18:00:00.123+00:00" -> epoch seconds, or nil.
local function parse_iso(s)
  if type(s) ~= "string" then return nil end
  local y, mo, d, h, mi, sec, rest =
    s:match("^(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)(.*)$")
  if not y then return nil end
  local t = os.time{ year = y, month = mo, day = d, hour = h, min = mi,
                     sec = sec, isdst = false } + utc_offset()
  local sign, oh, om = rest:match("([+-])(%d%d):?(%d%d)$")
  if sign then
    local off = tonumber(oh) * 3600 + tonumber(om) * 60
    t = t - (sign == "+" and off or -off)
  end
  return t
end

local function duration(seconds)
  if seconds <= 0 then return "now" end
  local m = math.floor(seconds / 60)
  local d, h = math.floor(m / 1440), math.floor(m % 1440 / 60)
  m = m % 60
  if d > 0 then return string.format("%dd %dh", d, h) end
  if h > 0 then return string.format("%dh %dm", h, m) end
  return string.format("%dm", m)
end

local DAYS = { "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" }
local MONTHS = { "Jan", "Feb", "Mar", "Apr", "May", "Jun",
                 "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" }

-- "Fri 22:00" in local time, or "12 Jan" when it is a week or more away.
local function clock(t)
  local d = os.date("*t", t)
  if t - os.time() >= 6 * 86400 then return d.day .. " " .. MONTHS[d.month] end
  return string.format("%s %02d:%02d", DAYS[d.wday], d.hour, d.min)
end

local function window_name(minutes)
  if minutes == 300 then return "5-hour" end
  if minutes == 10080 then return "Weekly" end
  if minutes > 0 and minutes % 1440 == 0 then return (minutes / 1440) .. "-day" end
  if minutes > 0 and minutes % 60 == 0 then return (minutes / 60) .. "-hour" end
  return "Limit"
end

local function title_case(s)
  return (tostring(s):gsub("[_-]", " "):gsub("(%a)(%w*)",
    function(a, b) return a:upper() .. b end))
end

-- Data -----------------------------------------------------------------------
--
-- Each provider is { name, plan, accent, limits, extras, error }.
-- A limit is { label, pct, resets_at, window (seconds), note }.
-- An extra is { label, value, note, rows }, where a row is { left, right }.

local CLAUDE_WINDOWS = {
  { "five_hour", "5-hour", 5 * 3600 },
  { "seven_day", "Weekly", 7 * 86400 },
  { "seven_day_opus", "Weekly · Opus", 7 * 86400 },
  { "seven_day_sonnet", "Weekly · Sonnet", 7 * 86400 },
}
local CLAUDE_GROUPS = {
  weekly    = { "Weekly", 7 * 86400 },
  session   = { "5-hour", 5 * 3600 },
  five_hour = { "5-hour", 5 * 3600 },
}
local CURRENCY = { GBP = "£", USD = "$", EUR = "€" }

-- Claude Code's version, for the request's User-Agent. Looked up once.
local claude_version
local function claude_cli_version()
  if not claude_version then
    local r = rex.exec({ "sh", "-c",
      'PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH" claude --version' },
      { timeout = 10 })
    claude_version = (r and r.ok and r.stdout:match("^(%d+%.%d+%.%d+)")) or "2.1.358"
  end
  return claude_version
end

-- Anthropic rate-limits the usage endpoint, so its answer is kept in a file
-- and asked for again at most once a minute, however many dashboards are open.
-- After a refusal it waits five minutes. The file outlives a config reload.
local CLAUDE_CACHE = CACHE_DIR .. "/agent-usage-claude.json"
local CLAUDE_EVERY, CLAUDE_BACKOFF, CLAUDE_KEEP = 60, 300, 6 * 3600
local claude_wait_until = 0

local function claude_cached()
  local f = io.open(CLAUDE_CACHE, "r")
  if not f then return nil end
  local saved = rex.json.decode(f:read("*a"))
  f:close()
  if type(saved) == "table" and type(saved.at) == "number" and type(saved.usage) == "table" then
    return saved.usage, os.time() - saved.at
  end
end

-- Returns the usage table and its age in seconds, plus a reason when the
-- numbers are old because a new fetch failed. Returns nil and a reason when
-- there is nothing to show.
local function claude_usage(token)
  local usage, age = claude_cached()
  if usage and age < CLAUDE_EVERY then return usage, age end
  local problem
  if os.time() < claude_wait_until then
    problem = "Anthropic is rate-limiting usage checks"
  else
    -- The token is passed on stdin so that it never shows in the process list.
    local r, err = rex.exec(
      { "curl", "-sS", "--max-time", "10", "-K", "-",
        "https://api.anthropic.com/api/oauth/usage?cedar_ember=1" },
      { timeout = 12, stdin =
          'header = "Authorization: Bearer ' .. token .. '"\n' ..
          'header = "anthropic-beta: oauth-2025-04-20"\n' ..
          'header = "x-app: cli"\n' ..
          'user-agent = "claude-cli/' .. claude_cli_version() .. ' (external, cli)"\n' })
    local fresh = r and r.ok and rex.json.decode(r.stdout)
    if type(fresh) == "table" and not fresh.error and fresh.type ~= "error" then
      rex.exec({ "mkdir", "-p", CACHE_DIR })
      local f = io.open(CLAUDE_CACHE, "w")
      if f then
        f:write(rex.json.encode({ at = os.time(), usage = fresh }))
        f:close()
      end
      return fresh, 0
    end
    local kind = type(fresh) == "table" and type(fresh.error) == "table" and fresh.error.type
    if kind == "rate_limit_error" then
      claude_wait_until = os.time() + CLAUDE_BACKOFF
      problem = "Anthropic is rate-limiting usage checks"
    elseif kind == "authentication_error" then
      problem = "Sign-in expired. Run Claude Code once to refresh it"
    elseif r == nil or not r.ok then
      problem = "Couldn't reach Anthropic"
    else
      problem = "Anthropic refused the usage check"
    end
  end
  if usage and age < CLAUDE_KEEP then return usage, age, problem end
  return nil, problem
end

local function claude()
  local p = { name = "Claude", accent = { 217, 119, 87 }, limits = {}, extras = {} }

  local cred = rex.exec(
    { "security", "find-generic-password", "-s", "Claude Code-credentials", "-w" },
    { timeout = 5 })
  if cred == nil or not cred.ok then
    p.error = "No Claude Code sign-in found in the keychain"
    return p
  end
  local parsed = rex.json.decode(cred.stdout)
  local oauth = parsed and parsed.claudeAiOauth
  if not oauth or not oauth.accessToken then
    p.error = "Couldn't read the Claude Code sign-in"
    return p
  end
  if oauth.subscriptionType then p.plan = title_case(oauth.subscriptionType) end

  local usage, age, problem = claude_usage(oauth.accessToken)
  if not usage then
    p.error = problem
    return p
  end
  if problem then
    p.stale = problem .. " · showing " .. duration(age) .. " ago"
  end

  -- Newer responses list every limit, including per-model ones, in `limits`.
  if type(usage.limits) == "table" then
    for _, l in ipairs(usage.limits) do
      if type(l) == "table" and type(l.percent) == "number" then
        local g = CLAUDE_GROUPS[l.group] or { title_case(l.group or l.kind or "Limit") }
        local model = type(l.scope) == "table" and type(l.scope.model) == "table"
          and l.scope.model.display_name
        p.limits[#p.limits + 1] = {
          label = g[1] .. " · " .. (model or "all models"),
          pct = l.percent_precise or l.percent,
          resets_at = parse_iso(l.resets_at), window = g[2],
        }
      end
    end
  end
  if #p.limits == 0 then
    for _, w in ipairs(CLAUDE_WINDOWS) do
      local u = usage[w[1]]
      if type(u) == "table" and type(u.utilization) == "number" then
        p.limits[#p.limits + 1] = { label = w[2], pct = u.utilization,
          resets_at = parse_iso(u.resets_at), window = w[3] }
      end
    end
  end
  if #p.limits == 0 then p.error = "No usage limits reported" end

  -- Limit resets: grants that refill a limit early, used with /limit-reset in
  -- Claude Code. The response calls this section `cedar_ember`.
  local resets = usage.cedar_ember
  if type(resets) == "table" and type(resets.grants) == "table" then
    -- Only the resets that are still there to use, soonest to expire first.
    local rows, count = {}, 0
    for _, g in ipairs(resets.grants) do
      if (g.resets_left or 0) > 0 then
        count = count + g.resets_left
        -- "New model launch: one more Fable reset at 12 months' tenure"
        -- becomes "Fable reset at 12 months' tenure".
        local name = tostring(g.label or g.id or "Reset")
        name = name:gsub("^[^:]*:%s*", ""):gsub("^one more%s+", ""):gsub("^one%s+", "")
        name = name:sub(1, 1):upper() .. name:sub(2)
        if g.resets_left > 1 then name = g.resets_left .. " × " .. name end
        if g.type then name = name .. " (" .. g.type .. ")" end
        local ends, expiry = parse_iso(g.ends_at), ""
        if ends then
          local d = os.date("*t", ends)
          expiry = "expires " .. d.day .. " " .. MONTHS[d.month] .. " " .. d.year
        end
        rows[#rows + 1] = { left = name, right = expiry, ends = ends or math.huge }
      end
    end
    table.sort(rows, function(x, y) return x.ends < y.ends end)
    p.extras[#p.extras + 1] = { label = "Resets available",
      value = count > 0 and tostring(count) or "none", rows = rows,
      note = count > 0 and "run /limit-reset in Claude Code to use one" or nil }
  end

  -- Extra usage: what has been spent beyond the plan's limits.
  local spend = usage.spend
  if type(spend) == "table" and type(spend.used) == "table"
      and type(spend.used.amount_minor) == "number" then
    local used = spend.used
    local amount = used.amount_minor / 10 ^ (used.exponent or 2)
    local symbol = CURRENCY[used.currency] or ((used.currency or "") .. " ")
    local note = spend.enabled and "on" or "off"
    if not spend.enabled and spend.disabled_reason then
      note = note .. " · " .. spend.disabled_reason:gsub("_", " ")
    end
    p.extras[#p.extras + 1] = { label = "Extra usage",
      value = string.format("%s%.2f spent", symbol, amount), note = note }
  end
  return p
end

local function find_key(value, key, depth)
  if type(value) ~= "table" or depth > 6 then return nil end
  if type(value[key]) == "table" then return value[key] end
  for _, v in pairs(value) do
    local hit = find_key(v, key, depth + 1)
    if hit then return hit end
  end
  return nil
end

-- Live limits from Codex's app server, or nil. grep stops at the answer, and
-- the pkill ends the sleep that was holding the server's input open. PATH is
-- widened because the Rex server doesn't have the shell's PATH.
local function codex_live()
  local r = rex.exec({ "sh", "-c", [[
    PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin:$PATH"
    { printf '%s\n' \
        '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"rex-agent-usage","title":"Rex Agent Usage","version":"0.1.0"}}}' \
        '{"jsonrpc":"2.0","method":"initialized"}' \
        '{"jsonrpc":"2.0","id":2,"method":"account/rateLimits/read"}'
      exec sleep 12
    } | codex app-server 2>/dev/null | { grep -m1 '"id":2'; pkill -P $$ -x sleep; }
  ]] }, { timeout = 15, cwd = HOME })
  if r == nil or r.stdout == "" then return nil end
  local reply = rex.json.decode(r.stdout)
  local limits = reply and reply.result and reply.result.rateLimits
  if type(limits) ~= "table" then return nil end
  local out = { plan_type = limits.planType }
  -- Reset credits: how many times a used-up limit can be reset early.
  local resets = reply.result.rateLimitResetCredits
  if type(resets) == "table" and type(resets.availableCount) == "number" then
    out.resets_available = resets.availableCount
  end
  for _, key in ipairs{ "primary", "secondary" } do
    local w = limits[key]
    if type(w) == "table" then
      out[key] = { used_percent = w.usedPercent,
                   window_minutes = w.windowDurationMins, resets_at = w.resetsAt }
    end
  end
  return out
end

-- The last report in the newest session log that has one, and how old it is.
local function codex_logged()
  local r = rex.exec({ "sh", "-c", [[
    for f in $(ls -t "$HOME"/.codex/sessions/*/*/*/*.jsonl 2>/dev/null | head -20); do
      line=$(grep '"rate_limits"' "$f" | tail -1)
      if [ -n "$line" ]; then printf '%s\n' "$line"; exit 0; fi
    done
    exit 1
  ]] }, { timeout = 10 })
  if r == nil or not r.ok then return nil end
  local event = rex.json.decode(r.stdout)
  local limits = find_key(event, "rate_limits", 0)
  if not limits then return nil end
  local seen = parse_iso(event.timestamp)
  return limits, seen and ("as of " .. duration(os.time() - seen) .. " ago") or nil
end

local function codex()
  local p = { name = "Codex", accent = { 16, 163, 127 }, limits = {}, extras = {} }
  local limits, note = codex_live()
  if not limits then limits, note = codex_logged() end
  if not limits then
    p.error = "Couldn't get usage from Codex. Check that it is signed in."
    return p
  end
  if limits.plan_type then p.plan = title_case(limits.plan_type) end
  for _, key in ipairs{ "primary", "secondary" } do
    local w = limits[key]
    if type(w) == "table" and type(w.used_percent) == "number" then
      local pct, resets = w.used_percent, w.resets_at
      -- A window that has reset since the report was written is empty again.
      if resets and resets <= os.time() then pct, resets = 0, nil end
      local minutes = w.window_minutes or 0
      p.limits[#p.limits + 1] = { label = window_name(minutes), pct = pct,
        resets_at = resets, window = minutes > 0 and minutes * 60 or nil,
        note = note }
    end
  end
  if #p.limits == 0 then p.error = "No usage limits reported" end
  if limits.resets_available then
    p.extras[#p.extras + 1] = { label = "Resets available",
      value = limits.resets_available > 0 and tostring(limits.resets_available) or "none" }
  end
  return p
end

-- Cursor --------------------------------------------------------------------

-- Prints Cursor's access token. Exit 3: Cursor was never set up here. 4: not
-- signed in. 5: the keychain wouldn't give up the key that decrypts the token.
--
-- Cursor stores the token as Chromium "safe storage": AES-128-CBC with a key
-- derived by PBKDF2-HMAC-SHA1 (salt "saltysalt", 1003 rounds) from a password
-- in the keychain, and an IV of sixteen spaces. Perl derives the key because
-- the system's openssl can't use a nine-byte salt.
local CURSOR_TOKEN = [[
DB="$HOME/Library/Application Support/Cursor/User/globalStorage/state.vscdb"
[ -f "$DB" ] || exit 3
V=$(/usr/bin/sqlite3 "file:$DB?mode=ro" "select value from ItemTable where key='cursorAuth/accessToken'" 2>/dev/null)
[ -n "$V" ] || exit 4
case "$V" in
  cursor-safe-storage:v1:*)
    for acct in "Cursor Key" "Cursor"; do
      CURSOR_SS=$(/usr/bin/security find-generic-password -s "Cursor Safe Storage" -a "$acct" -w 2>/dev/null) || continue
      export CURSOR_SS
      K=$(/usr/bin/perl -MDigest::SHA=hmac_sha1 -e '$p=$ENV{CURSOR_SS};$u=hmac_sha1("saltysalt".pack("N",1),$p);$k=$u;for(2..1003){$u=hmac_sha1($u,$p);$k^=$u}print unpack("H32",$k)')
      T=$(printf '%s' "${V#cursor-safe-storage:v1:}" | /usr/bin/base64 -D | tail -c +4 |
          /usr/bin/openssl enc -d -aes-128-cbc -K "$K" -iv 20202020202020202020202020202020 2>/dev/null)
      if [ -n "$T" ]; then printf '%s' "$T"; exit 0; fi
    done
    exit 5 ;;
  *) printf '%s' "$V" ;;
esac
]]

local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

-- Decodes base64url text, as a JWT uses.
local function base64url_decode(text)
  text = text:gsub("-", "+"):gsub("_", "/"):gsub("=", "")
  local out, bits, count = {}, 0, 0
  for i = 1, #text do
    local v = B64:find(text:sub(i, i), 1, true)
    if not v then return nil end
    bits = bits * 64 + (v - 1)
    count = count + 6
    if count >= 8 then
      count = count - 8
      local byte = math.floor(bits / 2 ^ count)
      out[#out + 1] = string.char(byte)
      bits = bits - byte * 2 ^ count
    end
  end
  return table.concat(out)
end

local function money(cents)
  return string.format("$%.2f", (cents or 0) / 100)
end

-- cursor.com is asked at most once a minute. The token is kept in memory, so
-- the keychain is read once, and a refused keychain isn't asked again for ten
-- minutes: each ask can put a permission prompt on screen.
local CURSOR_EVERY, CURSOR_RETRY = 60, 600
local cursor_token, cursor_blocked_until = nil, 0
local cursor_last = nil   -- { at, provider }

-- Turns cursor.com's usage summary into the Cursor section.
local function cursor_from(usage)
  local p = { name = "Cursor", accent = { 138, 162, 255 }, limits = {}, extras = {} }
  if usage.membershipType then p.plan = title_case(usage.membershipType) end
  local starts, ends = parse_iso(usage.billingCycleStart), parse_iso(usage.billingCycleEnd)
  local window = starts and ends and ends > starts and (ends - starts) or nil
  local individual = type(usage.individualUsage) == "table" and usage.individualUsage or {}
  local plan = type(individual.plan) == "table" and individual.plan or {}
  local function limit(label, pct)
    if type(pct) == "number" then
      p.limits[#p.limits + 1] = { label = label, pct = pct, resets_at = ends, window = window }
    end
  end

  -- Cursor reports percentages from 0 to 100. Without one, spend against the
  -- included amount stands in.
  local total = plan.totalPercentUsed
  if type(total) ~= "number" and type(plan.used) == "number"
      and type(plan.limit) == "number" and plan.limit > 0 then
    total = plan.used / plan.limit * 100
  end
  limit("Monthly · all models", total)
  limit("Monthly · Auto", plan.autoPercentUsed)
  limit("Monthly · API models", plan.apiPercentUsed)
  if #p.limits == 0 then p.error = "No usage limits reported" end

  if type(plan.limit) == "number" and plan.limit > 0 then
    p.extras[#p.extras + 1] = { label = "Included usage",
      value = money(plan.used) .. " of " .. money(plan.limit) }
  end
  local on_demand = individual.onDemand
  if type(on_demand) == "table" and (on_demand.enabled or (on_demand.used or 0) > 0) then
    p.extras[#p.extras + 1] = { label = "On-demand usage",
      value = money(on_demand.used) .. " spent",
      note = type(on_demand.limit) == "number" and ("limit " .. money(on_demand.limit)) or "no limit" }
  end
  return p
end

local function cursor_fetch()
  local p = { name = "Cursor", accent = { 138, 162, 255 }, limits = {}, extras = {} }

  if not cursor_token then
    if os.time() < cursor_blocked_until then
      p.error = "Allow access to \"Cursor Safe Storage\" in the keychain to read Cursor's sign-in"
      return p
    end
    local r = rex.exec({ "sh", "-c", CURSOR_TOKEN }, { timeout = 15 })
    if r and r.code == 3 then return nil end
    if r and r.code == 4 then
      p.error = "Cursor isn't signed in"
      return p
    end
    if r == nil or not r.ok or r.stdout == "" then
      cursor_blocked_until = os.time() + CURSOR_RETRY
      p.error = "Allow access to \"Cursor Safe Storage\" in the keychain to read Cursor's sign-in"
      return p
    end
    cursor_token = r.stdout
  end

  -- cursor.com takes the token as a session cookie, with the user's ID from
  -- the token's own `sub` claim in front.
  local payload = cursor_token:match("^[^.]+%.([^.]+)%.")
  local claims = payload and rex.json.decode(base64url_decode(payload) or "")
  local user = type(claims) == "table" and tostring(claims.sub or ""):match("([%w%._-]+)$")
  if not user then
    cursor_token = nil
    p.error = "Couldn't read Cursor's sign-in"
    return p
  end
  if type(claims.exp) == "number" and claims.exp < os.time() + 60 then
    cursor_token = nil
    p.error = "Cursor's sign-in has expired. Open Cursor once to renew it."
    return p
  end

  -- The cookie is passed on stdin so that it never shows in the process list.
  local r = rex.exec(
    { "curl", "-sS", "--max-time", "10", "-K", "-", "https://cursor.com/api/usage-summary" },
    { timeout = 12, stdin =
        'header = "Accept: application/json"\n' ..
        'header = "Cookie: WorkosCursorSessionToken=' .. user .. "%3A%3A" .. cursor_token .. '"\n' })
  local usage = r and r.ok and rex.json.decode(r.stdout)
  if type(usage) ~= "table" or usage.error then
    if r and r.ok then cursor_token = nil end   -- refused: read the sign-in again next time
    p.error = (r and r.ok) and "Cursor refused the usage check. Open Cursor once to renew its sign-in."
      or "Couldn't reach cursor.com"
    return p
  end

  return cursor_from(usage)
end

local function cursor()
  if cursor_last and os.time() - cursor_last.at < CURSOR_EVERY then
    return cursor_last.provider
  end
  local p = cursor_fetch()
  if p and not p.error then cursor_last = { at = os.time(), provider = p } end
  return p
end

-- The last good answer from each provider. When a fetch fails, the dashboard
-- keeps showing it for up to ten minutes, marked with its age.
local last_good = {}
local shown = nil   -- what the dashboard drew last, for redrawing at a new size

local function gather()
  local providers = {}
  for _, fetch in ipairs{ claude, codex, cursor } do
    local p = fetch()
    local kept = p and last_good[p.name]
    if not p then
      -- This provider isn't set up here, so it has no section.
    elseif not p.error then
      last_good[p.name] = { at = os.time(), data = p }
    elseif kept and os.time() - kept.at < 600 then
      kept.data.stale = "couldn't refresh · showing "
        .. duration(os.time() - kept.at) .. " ago"
      p = kept.data
    end
    providers[#providers + 1] = p
  end
  shown = providers
  return providers
end

-- Made-up numbers that show every part of the dashboard, for screenshots and
-- for trying it without an account: `rex do agent_usage demo=true`.
local function demo()
  local now = os.time()
  return {
    { name = "Claude", plan = "Max", accent = { 217, 119, 87 },
      limits = {
        { label = "5-hour · all models", pct = 34, window = 5 * 3600,
          resets_at = now + 2 * 3600 + 600 },
        { label = "Weekly · all models", pct = 62, window = 7 * 86400,
          resets_at = now + 2 * 86400 + 5 * 3600 },
        { label = "Weekly · Opus", pct = 81, window = 7 * 86400,
          resets_at = now + 2 * 86400 + 5 * 3600 },
      },
      extras = {
        { label = "Resets available", value = "1",
          rows = { { left = "Opus reset (full)", right = "expires 9 Mar 2027" } },
          note = "run /limit-reset in Claude Code to use one" },
        { label = "Extra usage", value = "$4.20 spent", note = "on" },
      } },
    { name = "Codex", plan = "Plus", accent = { 16, 163, 127 },
      limits = {
        { label = "5-hour", pct = 12, window = 5 * 3600, resets_at = now + 4 * 3600 + 1200 },
        { label = "Weekly", pct = 93, window = 7 * 86400, resets_at = now + 3 * 86400 },
      },
      extras = { { label = "Resets available", value = "none" } } },
    cursor_from{
      membershipType = "pro",
      billingCycleStart = os.date("!%Y-%m-%dT%H:%M:%S.000Z", now - 12 * 86400),
      billingCycleEnd = os.date("!%Y-%m-%dT%H:%M:%S.000Z", now + 18 * 86400),
      individualUsage = {
        plan = { used = 950, limit = 2000, totalPercentUsed = 47.5,
                 autoPercentUsed = 21, apiPercentUsed = 62 },
        onDemand = { enabled = true, used = 350, limit = 5000 },
      },
    },
  }
end

-- Rendering ------------------------------------------------------------------

local ESC = "\27["
local RESET = ESC .. "0m"
local function fg(c) return string.format("%s38;2;%d;%d;%dm", ESC, c[1], c[2], c[3]) end
local BOLD = ESC .. "1m"

local INK    = { 236, 236, 240 }  -- main text
local MUTED  = { 138, 138, 150 }  -- secondary text
local FAINT  = { 62, 62, 72 }     -- empty bar, rules
local GREEN  = { 110, 200, 130 }
local AMBER  = { 240, 180, 70 }
local RED    = { 240, 95, 95 }

local function mix(a, b, t)
  return { a[1] + (b[1] - a[1]) * t, a[2] + (b[2] - a[2]) * t, a[3] + (b[3] - a[3]) * t }
end

-- The number of characters in a UTF-8 string: every byte that starts one.
local function width_of(s)
  local _, continuation = s:gsub("[\128-\191]", "")
  return #s - continuation
end

-- A segment is { text, colour, bold }.
local function paint(segs)
  local out = {}
  for _, s in ipairs(segs) do
    out[#out + 1] = (s[3] and BOLD or "") .. fg(s[2] or INK) .. s[1] .. RESET
  end
  return table.concat(out)
end
local function measure(segs)
  local n = 0
  for _, s in ipairs(segs) do n = n + width_of(s[1]) end
  return n
end

-- `text` broken at spaces into lines of at most `w` characters.
local function wrap(text, w)
  local out, line = {}, ""
  for word in tostring(text):gmatch("%S+") do
    if line ~= "" and width_of(line) + 1 + width_of(word) > w then
      out[#out + 1] = line
      line = word
    else
      line = (line == "" and word) or (line .. " " .. word)
    end
  end
  if line ~= "" then out[#out + 1] = line end
  return out
end

-- One line with `left` at the left edge and `right` at the right edge.
local function spread(w, left, right)
  local gap = math.max(1, w - measure(left) - measure(right))
  return paint(left) .. string.rep(" ", gap) .. paint(right)
end

-- The bar's colour at this level of use: the provider's own colour while
-- there is room, amber from 75%, red from 90%.
local function level_colour(pct, accent)
  if pct >= 90 then return RED end
  if pct >= 75 then return AMBER end
  return accent
end

-- A bar `w` cells wide. The filled part fades from a darker shade up to the
-- level colour. `pace`, from 0 to 1, marks how much of the window has passed.
local function bar(w, pct, accent, pace)
  local colour = level_colour(pct, accent)
  local dark = mix(colour, { 0, 0, 0 }, 0.45)
  local filled = math.floor(math.max(0, math.min(100, pct)) / 100 * w + 0.5)
  if pct > 0 and filled == 0 then filled = 1 end
  local tick = pace and pace > 0 and pace < 1 and math.floor(pace * w) + 1 or nil
  local out = {}
  for i = 1, w do
    if i == tick then
      out[#out + 1] = fg(INK) .. "┃"
    elseif i <= filled then
      out[#out + 1] = fg(mix(dark, colour, filled > 1 and (i - 1) / (filled - 1) or 1)) .. "━"
    else
      out[#out + 1] = fg(FAINT) .. "━"
    end
  end
  return table.concat(out) .. RESET
end

local function render(providers, cols, rows)
  cols = math.max(24, cols or 80)
  -- A narrow pane, such as a phone's, gets thin margins and stacked lines.
  local narrow = cols < 60
  local w = narrow and (cols - 4) or math.min(cols - 6, 68)
  local lines = {}
  local function add(s) lines[#lines + 1] = s or "" end
  -- `left` and `right` on one line if they fit, otherwise on two.
  local function pair(left, right)
    if #right == 0 then
      if #left > 0 then add(paint(left)) end
    elseif measure(left) + measure(right) + 1 <= w then
      add(spread(w, left, right))
    else
      -- Stacked. A single long piece of text on the left is wrapped as well.
      if #left == 1 and measure(left) > w then
        for _, t in ipairs(wrap(left[1][1], w)) do
          add(paint{ { t, left[1][2], left[1][3] } })
        end
      elseif #left > 0 then
        add(paint(left))
      end
      add(paint(right))
    end
  end

  add(spread(w, { { "Agent Usage", INK, true } },
                { { "● ", GREEN }, { "live " .. os.date("%H:%M:%S"), MUTED } }))
  add(fg(FAINT) .. string.rep("─", w) .. RESET)

  for _, p in ipairs(providers) do
    add()
    add(spread(w, { { "● ", p.accent }, { p.name, INK, true } },
                  { { p.plan or "", MUTED } }))
    if p.error then
      add()
      for _, t in ipairs(wrap(p.error, w)) do add(paint{ { t, AMBER } }) end
    elseif p.stale then
      for _, t in ipairs(wrap(p.stale, w)) do add(paint{ { t, AMBER } }) end
    end
    for _, l in ipairs(p.limits) do
      local colour = level_colour(l.pct, p.accent)
      local pace
      if l.window and l.resets_at then
        pace = 1 - (l.resets_at - os.time()) / l.window
        if pace < 0 or pace > 1 then pace = nil end
      end
      add()
      add(spread(w, { { l.label, INK } },
        { { string.format("%d%%", math.floor(l.pct + 0.5)), colour, true } }))
      add(bar(w, l.pct, p.accent, pace))

      local left = {}
      if l.resets_at then
        left[#left + 1] = { "resets in " .. duration(l.resets_at - os.time())
          .. " · " .. clock(l.resets_at), MUTED }
      end
      if l.note then
        left[#left + 1] = { (#left > 0 and " · " or "") .. l.note, MUTED }
      end
      local right = {}
      if pace then
        local delta = math.floor(l.pct - pace * 100 + 0.5)
        if delta > 0 then
          right[1] = { delta .. (delta == 1 and " pt" or " pts") .. " over pace", AMBER }
        elseif delta < 0 then
          right[1] = { -delta .. (delta == -1 and " pt" or " pts") .. " under pace", GREEN }
        else
          right[1] = { "on pace", MUTED }
        end
      end
      pair(left, right)
    end
    for _, e in ipairs(p.extras) do
      add()
      pair({ { e.label, INK } }, { { e.value, INK } })
      for _, r in ipairs(e.rows or {}) do
        pair({ { r.left, MUTED } }, { { r.right, MUTED } })
      end
      for _, t in ipairs(wrap(e.note or "", w)) do add(paint{ { t, MUTED } }) end
    end
  end

  add()
  add(fg(FAINT) .. string.rep("─", w) .. RESET)
  pair({ { "r", INK, true }, { " refresh   ", MUTED },
         { "q", INK, true }, { " close", MUTED } },
       { { "┃ even pace", MUTED } })

  -- Centre the block in the pane. Each line clears what was under it, so a
  -- new frame can be drawn over the old one without a flash.
  -- A short pane loses the blank lines first, from the bottom up, and then
  -- whatever still doesn't fit, so that the frame never scrolls.
  rows = rows or 0
  if rows > 0 then
    local i = #lines
    while #lines > rows and i >= 1 do
      if lines[i] == "" then table.remove(lines, i) end
      i = i - 1
    end
    while #lines > rows do table.remove(lines) end
  end
  local left = string.rep(" ", math.max(0, math.floor((cols - w) / 2)))
  local top = math.max(0, math.floor((rows - #lines) / 2))
  local CLEAR_LINE, CLEAR_BELOW = ESC .. "K", ESC .. "J"
  local out = {}
  for _ = 1, top do out[#out + 1] = CLEAR_LINE end
  for _, l in ipairs(lines) do out[#out + 1] = left .. l .. CLEAR_LINE end
  return table.concat(out, "\r\n") .. CLEAR_BELOW
end

-- The dashboard pane ---------------------------------------------------------
--
-- The pane runs this loop. Every second it checks for a key and for a change
-- of size. It asks the action for a frame at the pane's size: with new numbers
-- every 15 seconds, and from the numbers it already has after a resize.

local PANE = [[
REX_BIN=$(command -v rex) || REX_BIN="$HOME/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex"
FRAME="$HOME/.cache/rex/agent-usage.ansi"
EVERY=15
printf '\033[?1049h\033[?25l'            # the alternate screen, no cursor
trap 'printf "\033[?25h\033[?1049l"' EXIT
size() { stty size 2>/dev/null || echo "24 80"; }
# draw MODE: "fetch" gets new numbers, "cached" redraws the ones already shown.
draw() {
  set -- "$1" $(size)
  "$REX_BIN" do agent_usage render=true demo="$DEMO" cached="$([ "$1" = cached ] && echo true || echo false)" \
    rows="$2" cols="$3" >/dev/null 2>&1
  printf '\033[H'
  cat "$FRAME" 2>/dev/null || printf '\n  Could not load usage.\n'
}
printf '\033[2J\033[H\n\n   \033[38;2;138;138;150mLoading usage…\033[0m'
draw fetch
last_size=$(size); since=0
while true; do
  key=""
  if IFS= read -rsn1 -t 1 key; then
    case "$key" in
      r|R) draw fetch; since=0 ;;
      *) exit 0 ;;
    esac
    continue
  fi
  since=$((since + 1))
  now_size=$(size)
  if [ "$now_size" != "$last_size" ]; then
    last_size=$now_size
    printf '\033[2J'
    draw cached
  fi
  if [ "$since" -ge "$EVERY" ]; then draw fetch; since=0; fi
done
]]

-- A phone's window is small, so there the dashboard takes nearly all of it.
local function bounds_for(ctx)
  if ctx.client_id then
    local client = rex.call("client.inspect", { client_id = ctx.client_id })
    local info = type(client) == "table" and (client.info or (client.client and client.client.info))
    if type(info) == "table" and info.platform == "ios" then
      return { 0.02, 0.03, 0.96, 0.94 }
    end
  end
  return { 0.2, 0.12, 0.6, 0.76 }
end

local function open_dashboard(ctx, demo_mode)
  local layer, err = rex.session.new_layer{
    bounds = bounds_for(ctx),
    focus  = true,
    layout = rex.layout.block{
      flavor  = "com.superlogical.terminal.shell",
      label   = "Agent Usage",
      options = { command = { "bash", "-c",
        "DEMO=" .. (demo_mode and "true" or "false") .. "\n" .. PANE } },
    },
  }
  if err ~= nil then error(err, 0) end
  return layer
end

-- Action ---------------------------------------------------------------------

rex.action{
  name        = "agent_usage",
  title       = "Agent Usage",
  description = "Show how much of your Claude, Codex and Cursor subscription limits are used",
  category    = "Agents",
  keywords    = "claude codex cursor limits quota subscription usage",
  args        = { print = "boolean?", render = "boolean?", cached = "boolean?",
                  demo = "boolean?",
                  cols = "integer?", rows = "integer?" },
  run         = function(ctx, args)
    -- `rex do agent_usage print=true` returns the numbers as JSON.
    if args.print then return { providers = gather() } end
    -- The dashboard pane calls this to draw a frame at its own size.
    if args.render then
      rex.exec({ "mkdir", "-p", CACHE_DIR })
      local f, err = io.open(FRAME, "w")
      if not f then error(err, 0) end
      local providers = (args.demo and demo()) or (args.cached and shown) or gather()
      f:write(render(providers, args.cols, args.rows))
      f:close()
      return
    end
    open_dashboard(ctx, args.demo)
  end,
}
