-- Unit tests for plugins/balance-after/balance_after.lua using a lightweight Lua 5.4 host stub.
-- Runs cleanly under standard `lua5.4` without requiring a compiled Zhang binary.

local null = {}
json = {
  null = null,
  object = function(t) return t or {} end,
  array = function(t) return t or {} end,
}

-- Minimal exact scaled-integer decimal stub (supports up to 4 fractional digits, sufficient for unit tests).
local SCALE = 10000
local DEC_MT = {}

local function parse_scaled(v)
  if type(v) == "table" and getmetatable(v) == DEC_MT then return v._scaled, v._text end
  if type(v) == "number" then
    assert(math.type(v) == "integer", "float not allowed")
    return v * SCALE, tostring(v)
  end
  assert(type(v) == "string", "decimal expects string or integer")
  local sign, int_p, frac_p = v:match("^([+-]?)(%d*)%.?(%d*)$")
  assert(sign and (int_p ~= "" or frac_p ~= ""), "bad decimal: " .. v)
  assert(#frac_p <= 4, "stub supports up to 4 decimals")
  local frac_padded = frac_p .. string.rep("0", 4 - #frac_p)
  local mag = (tonumber(int_p ~= "" and int_p or "0") * SCALE) + tonumber(frac_padded)
  local scaled = (sign == "-") and -mag or mag
  local clean_int = int_p ~= "" and int_p or "0"
  local text = (scaled == 0 and "" or (sign == "-" and "-" or "")) .. clean_int .. (frac_p ~= "" and ("." .. frac_p) or "")
  return scaled, text
end

local function format_scaled(n)
  if n == 0 then return "0" end
  local neg = n < 0
  local m = neg and -n or n
  local whole = m // SCALE
  local frac = m % SCALE
  local s = tostring(whole)
  if frac ~= 0 then
    local f = string.format("%04d", frac):gsub("0+$", "")
    s = s .. "." .. f
  end
  return (neg and "-" or "") .. s
end

local function mkdec(scaled, text)
  return setmetatable({ _scaled = scaled, _text = text or format_scaled(scaled) }, DEC_MT)
end

DEC_MT.__tostring = function(self) return self._text end

local decimal_api = setmetatable({
  add = function(a, b)
    local sa = parse_scaled(a)
    local sb = parse_scaled(b)
    return mkdec(sa + sb)
  end,
  sub = function(a, b)
    local sa = parse_scaled(a)
    local sb = parse_scaled(b)
    return mkdec(sa - sb)
  end,
  neg = function(a)
    local sa = parse_scaled(a)
    return mkdec(-sa)
  end,
  abs = function(a)
    local sa = parse_scaled(a)
    return mkdec(sa < 0 and -sa or sa)
  end,
  cmp = function(a, b)
    local sa = parse_scaled(a)
    local sb = parse_scaled(b)
    if sa < sb then return -1 elseif sa > sb then return 1 else return 0 end
  end,
  sign = function(a)
    local sa = parse_scaled(a)
    if sa < 0 then return -1 elseif sa > 0 then return 1 else return 0 end
  end,
  is_zero = function(a)
    local sa = parse_scaled(a)
    return sa == 0
  end,
}, {
  __call = function(_, v)
    local sc, txt = parse_scaled(v)
    return mkdec(sc, txt)
  end,
})

local mock_config = {}
local mock_query_handler = function() return { columns = {}, rows = {} } end
local mock_schema = { tables = { { name = "entries", columns = { { name = "id" }, { name = "filename" } } } } }

zhang = {
  api_version = 1,
  decimal = decimal_api,
  config = function(k) return mock_config[k] end,
  str = function(v) return { type = "str", value = v } end,
  date = function(v) return { type = "date", value = v } end,
  set = function(v) return { type = "set", value = v } end,
  query_schema = function() return mock_schema end,
  query_params = function(bql, params) return mock_query_handler(bql, params) end,
}

local plugin_path = arg[1] or "plugins/balance-after/balance_after.lua"
local M = assert(loadfile(plugin_path))()

-- 1. Manifest assertions
assert(M.name == "balance-after", "name mismatch")
assert(M.analysis_abi == 1, "analysis_abi must be 1")
assert(M.namespace == "balance_after", "namespace mismatch")
assert(#M.consumes == 0 and #M.open_meta == 0, "general ledger analyzer must have empty consumes and open_meta")
assert(#M.tables == 1 and M.tables[1].name == "checks", "checks table missing")
assert(#M.tables[1].columns == 12, "expected 12 columns in #balance_after_checks")

-- 2. End-to-end mocked analysis: ok -> diverged (missing 210) -> carried, plus invalid meta
mock_config = {}
mock_query_handler = function(bql, _params)
  if bql:find("WHERE meta%(:key%) IS NOT NULL") then
    return {
      rows = {
        { "t1", 1, "2026-12-20", "09:00:00", "Assets:Transit:Suica", 0, "JPY", { { key = "balance_after", value = "2,000 JPY" } } },
        { "t2", 2, "2026-12-21", "08:30:00", "Assets:Transit:Suica", 0, "JPY", { { key = "balance_after", value = "1580" } } },
        { "t3", 3, "2026-12-22", "08:30:00", "Assets:Transit:Suica", 0, "JPY", { { key = "balance_after", value = "1380 JPY" } } },
        { "t4", 4, "2026-12-23", "08:30:00", "Assets:Transit:Suica", 0, "JPY", { { key = "balance_after", value = "bad-val" } } },
      },
    }
  elseif bql:find("last%(units%(account_balance%)%)") then
    return {
      rows = {
        { "t1", "Assets:Transit:Suica", { positions = { { units = { number = "2000", currency = "JPY" } } } } },
        { "t2", "Assets:Transit:Suica", { positions = { { units = { number = "1790", currency = "JPY" } } } } },
        { "t3", "Assets:Transit:Suica", { positions = { { units = { number = "1590", currency = "JPY" } } } } },
      },
    }
  elseif bql:find("FROM #entries") then
    return {
      rows = {
        { "t1", "main.zhang" },
        { "t2", "main.zhang" },
        { "t3", "main.zhang" },
      },
    }
  elseif bql:find("sum%(number%)") then
    return { rows = {} }
  end
  error("Unexpected query: " .. bql)
end

local out = M.analyze({})
assert(#out.tables.checks == 3, "expected 3 valid checkpoint rows")
assert(out.tables.checks[1][9] == "ok")
assert(out.tables.checks[2][9] == "diverged")
assert(out.tables.checks[2][8] == "210")
assert(out.tables.checks[2][10] == "2026-12-20")
assert(out.tables.checks[2][11] == "main.zhang")
assert(out.tables.checks[3][9] == "carried")
assert(#out.diagnostics == 2, "expected 1 BalanceAfterInvalid + 1 BalanceAfterMismatch")
assert(out.diagnostics[1].kind == "BalanceAfterInvalid")
assert(out.diagnostics[2].kind == "BalanceAfterMismatch")
assert(out.diagnostics[2].target.txn == "t2")
assert(out.diagnostics[2].metas.txn_id == nil and out.diagnostics[2].metas.account_name == nil)

-- 3. report = "all" reports carried checkpoints as well
mock_config = { report = "all" }
local out_all = M.analyze({})
assert(#out_all.diagnostics == 3, "expected 1 BalanceAfterInvalid + 2 BalanceAfterMismatch under report=all")
assert(out_all.diagnostics[3].metas.status == "carried")

-- 4. Single-point typo hint when diverged is followed immediately by ok
mock_config = {}
mock_query_handler = function(bql, _params)
  if bql:find("WHERE meta%(:key%) IS NOT NULL") then
    return {
      rows = {
        { "t1", 1, "2026-12-20", "09:00:00", "Assets:Transit:Suica", 0, "JPY", { { key = "balance_after", value = "2000 JPY" } } },
        { "t2", 2, "2026-12-21", "08:30:00", "Assets:Transit:Suica", 0, "JPY", { { key = "balance_after", value = "1700 JPY" } } },
        { "t3", 3, "2026-12-22", "08:30:00", "Assets:Transit:Suica", 0, "JPY", { { key = "balance_after", value = "1600 JPY" } } },
      },
    }
  elseif bql:find("last%(units%(account_balance%)%)") then
    return {
      rows = {
        { "t1", "Assets:Transit:Suica", { positions = { { units = { number = "2000", currency = "JPY" } } } } },
        { "t2", "Assets:Transit:Suica", { positions = { { units = { number = "1790", currency = "JPY" } } } } },
        { "t3", "Assets:Transit:Suica", { positions = { { units = { number = "1600", currency = "JPY" } } } } },
      },
    }
  elseif bql:find("FROM #entries") then
    return { rows = { { "t1", "main.zhang" }, { "t2", "main.zhang" }, { "t3", "main.zhang" } } }
  elseif bql:find("sum%(number%)") then
    return { rows = {} }
  end
  error("Unexpected query: " .. bql)
end

local out_typo = M.analyze({})
assert(#out_typo.diagnostics == 1)
assert(out_typo.diagnostics[1].message:find("typo or receipt OCR error", 1, true), "missing typo hint")

-- 5. Same-day ordering swap hint
mock_query_handler = function(bql, _params)
  if bql:find("WHERE meta%(:key%) IS NOT NULL") then
    return {
      rows = {
        { "t1", 1, "2026-12-24", "00:00:00", "Assets:Transit:Suica", 0, "JPY", { { key = "balance_after", value = "1790 JPY" } } },
        { "t2", 2, "2026-12-24", "08:30:00", "Assets:Transit:Suica", 0, "JPY", { { key = "balance_after", value = "790 JPY" } } },
      },
    }
  elseif bql:find("last%(units%(account_balance%)%)") then
    return {
      rows = {
        { "t1", "Assets:Transit:Suica", { positions = { { units = { number = "2000", currency = "JPY" } } } } },
        { "t2", "Assets:Transit:Suica", { positions = { { units = { number = "1790", currency = "JPY" } } } } },
      },
    }
  elseif bql:find("FROM #entries") then
    return { rows = { { "t1", "main.zhang" }, { "t2", "main.zhang" } } }
  elseif bql:find("sum%(number%)") then
    return {
      rows = {
        { "t1", 1, "2026-12-24", "00:00:00", "Assets:Transit:Suica", "JPY", "1000", "Station Kiosk", "Suica top-up" },
        { "t2", 2, "2026-12-24", "08:30:00", "Assets:Transit:Suica", "JPY", "-210", "JR East", "Morning ride" },
      },
    }
  end
  error("Unexpected query: " .. bql)
end

local out_swap = M.analyze({})
assert(#out_swap.diagnostics == 2)
assert(out_swap.diagnostics[1].message:find("before this transaction", 1, true), "missing before swap hint")
assert(out_swap.diagnostics[2].message:find("after this transaction", 1, true), "missing after swap hint")

print("[PASS] All Lua 5.4 unit tests passed!")
