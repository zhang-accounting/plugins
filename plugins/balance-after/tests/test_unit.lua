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
  elseif bql:find("flag = 'P'") then
    return { rows = {} }
  elseif bql:find("sum%(number%)") then
    return { rows = {} }
  end
  error("Unexpected query: " .. bql)
end

local out_typo = M.analyze({})
assert(#out_typo.diagnostics == 1)
assert(out_typo.diagnostics[1].message:find("typo or receipt OCR error", 1, true), "missing typo hint")

-- 5. Same-day ordering swap hint (strong assertions on full direction + amount phrases, M1)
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
  elseif bql:find("flag = 'P'") then
    return { rows = {} }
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
assert(
  out_swap.diagnostics[1].message:find('(08:30:00, -210 JPY) before this transaction would reconcile', 1, true),
  "missing full before swap hint: " .. out_swap.diagnostics[1].message
)
assert(
  out_swap.diagnostics[2].message:find('(00:00:00, +1000 JPY) after this transaction would reconcile', 1, true),
  "missing full after swap hint: " .. out_swap.diagnostics[2].message
)

-- 6. H1 Anti-example A: missing -210 prior day + same-day round-trip (-210 morning, -210 evening)
-- Must NOT emit a same-day swap hint (both with evening checkpoint and with next-day carried checkpoint).
mock_config = {}
mock_query_handler = function(bql, _params)
  if bql:find("WHERE meta%(:key%) IS NOT NULL") then
    return {
      rows = {
        -- Account 1: evening has checkpoint (Guard 1 blocks)
        { "a1", 1, "2026-12-20", "09:00:00", "Assets:Transit:Suica", 0, "JPY", { { key = "balance_after", value = "3000 JPY" } } },
        { "a2", 2, "2026-12-22", "08:30:00", "Assets:Transit:Suica", 0, "JPY", { { key = "balance_after", value = "2580 JPY" } } },
        { "a3", 3, "2026-12-22", "18:30:00", "Assets:Transit:Suica", 0, "JPY", { { key = "balance_after", value = "2370 JPY" } } },
        -- Account 2: evening has no checkpoint, next day carries +210 (Guard 2 blocks)
        { "b1", 4, "2026-12-20", "09:00:00", "Assets:Transit:PASMO", 0, "JPY", { { key = "balance_after", value = "3000 JPY" } } },
        { "b2", 5, "2026-12-22", "08:30:00", "Assets:Transit:PASMO", 0, "JPY", { { key = "balance_after", value = "2580 JPY" } } },
        { "b4", 7, "2026-12-23", "08:30:00", "Assets:Transit:PASMO", 0, "JPY", { { key = "balance_after", value = "2160 JPY" } } },
      },
    }
  elseif bql:find("last%(units%(account_balance%)%)") then
    return {
      rows = {
        { "a1", "Assets:Transit:Suica", { positions = { { units = { number = "3000", currency = "JPY" } } } } },
        { "a2", "Assets:Transit:Suica", { positions = { { units = { number = "2790", currency = "JPY" } } } } },
        { "a3", "Assets:Transit:Suica", { positions = { { units = { number = "2580", currency = "JPY" } } } } },
        { "b1", "Assets:Transit:PASMO", { positions = { { units = { number = "3000", currency = "JPY" } } } } },
        { "b2", "Assets:Transit:PASMO", { positions = { { units = { number = "2790", currency = "JPY" } } } } },
        { "b4", "Assets:Transit:PASMO", { positions = { { units = { number = "2370", currency = "JPY" } } } } },
      },
    }
  elseif bql:find("FROM #entries") then
    return { rows = {} }
  elseif bql:find("flag = 'P'") then
    return { rows = {} }
  elseif bql:find("sum%(number%)") then
    return {
      rows = {
        { "a2", 2, "2026-12-22", "08:30:00", "Assets:Transit:Suica", "JPY", "-210", "JR East", "Morning" },
        { "a3", 3, "2026-12-22", "18:30:00", "Assets:Transit:Suica", "JPY", "-210", "JR East", "Evening" },
        { "b2", 5, "2026-12-22", "08:30:00", "Assets:Transit:PASMO", "JPY", "-210", "Metro", "Morning" },
        { "b3", 6, "2026-12-22", "18:30:00", "Assets:Transit:PASMO", "JPY", "-210", "Metro", "Evening" },
      },
    }
  end
  error("Unexpected query: " .. bql)
end

local out_anti_a = M.analyze({})
assert(#out_anti_a.diagnostics == 2, "expected 2 diverged diagnostics for anti-example A")
for _, diag in ipairs(out_anti_a.diagnostics) do
  assert(not diag.message:find("moving same-day transaction", 1, true), "false swap hint on anti-example A: " .. diag.message)
  assert(not diag.message:find("would reconcile", 1, true), "false reconcile hint on anti-example A: " .. diag.message)
end

-- 7. H1 Anti-example B: same transaction duplicated on the same day with identical amount and balance_after
mock_config = {}
mock_query_handler = function(bql, _params)
  if bql:find("WHERE meta%(:key%) IS NOT NULL") then
    return {
      rows = {
        { "d1", 1, "2026-12-20", "09:00:00", "Assets:Transit:Suica", 0, "JPY", { { key = "balance_after", value = "1000 JPY" } } },
        { "d2", 2, "2026-12-24", "08:30:00", "Assets:Transit:Suica", 0, "JPY", { { key = "balance_after", value = "790 JPY" } } },
        { "d3", 3, "2026-12-24", "08:30:00", "Assets:Transit:Suica", 0, "JPY", { { key = "balance_after", value = "790 JPY" } } },
      },
    }
  elseif bql:find("last%(units%(account_balance%)%)") then
    return {
      rows = {
        { "d1", "Assets:Transit:Suica", { positions = { { units = { number = "1000", currency = "JPY" } } } } },
        { "d2", "Assets:Transit:Suica", { positions = { { units = { number = "790", currency = "JPY" } } } } },
        { "d3", "Assets:Transit:Suica", { positions = { { units = { number = "580", currency = "JPY" } } } } },
      },
    }
  elseif bql:find("FROM #entries") then
    return { rows = {} }
  elseif bql:find("flag = 'P'") then
    return { rows = {} }
  elseif bql:find("sum%(number%)") then
    return {
      rows = {
        { "d2", 2, "2026-12-24", "08:30:00", "Assets:Transit:Suica", "JPY", "-210", "JR East", "Morning ride" },
        { "d3", 3, "2026-12-24", "08:30:00", "Assets:Transit:Suica", "JPY", "-210", "JR East", "Morning ride" },
      },
    }
  end
  error("Unexpected query: " .. bql)
end

local out_anti_b = M.analyze({})
assert(#out_anti_b.diagnostics == 1, "expected 1 diverged diagnostic for duplicate txn")
assert(
  not out_anti_b.diagnostics[1].message:find("moving same-day transaction", 1, true),
  "false swap hint on duplicate txn: " .. out_anti_b.diagnostics[1].message
)

-- 8. M4: pad transaction (flag='P') between diverged and ok suppresses typo/OCR hint
mock_config = {}
mock_query_handler = function(bql, _params)
  if bql:find("WHERE meta%(:key%) IS NOT NULL") then
    return {
      rows = {
        { "p1", 1, "2026-12-01", "00:00:00", "Assets:Transit:Suica", 0, "JPY", { { key = "balance_after", value = "1000 JPY" } } },
        { "p2", 2, "2026-12-02", "00:00:00", "Assets:Transit:Suica", 0, "JPY", { { key = "balance_after", value = "700 JPY" } } },
        { "p4", 4, "2026-12-04", "00:00:00", "Assets:Transit:Suica", 0, "JPY", { { key = "balance_after", value = "550 JPY" } } },
      },
    }
  elseif bql:find("last%(units%(account_balance%)%)") then
    return {
      rows = {
        { "p1", "Assets:Transit:Suica", { positions = { { units = { number = "1000", currency = "JPY" } } } } },
        { "p2", "Assets:Transit:Suica", { positions = { { units = { number = "800", currency = "JPY" } } } } },
        { "p4", "Assets:Transit:Suica", { positions = { { units = { number = "550", currency = "JPY" } } } } },
      },
    }
  elseif bql:find("FROM #entries") then
    return { rows = {} }
  elseif bql:find("flag = 'P'") then
    return { rows = { { "Assets:Transit:Suica", "JPY", 3 } } }
  elseif bql:find("sum%(number%)") then
    return { rows = {} }
  end
  error("Unexpected query: " .. bql)
end

local out_pad = M.analyze({})
assert(#out_pad.diagnostics == 1)
assert(
  not out_pad.diagnostics[1].message:find("typo or receipt OCR error", 1, true),
  "pad recovery must not emit typo/OCR hint: " .. out_pad.diagnostics[1].message
)

-- 9. L1: invalid report config emits BalanceAfterInvalid on plugin and falls back to "first";
-- diverged followed by another diverged (not ok) must NOT emit typo/OCR hint.
mock_config = { report = "invalid-mode" }
mock_query_handler = function(bql, _params)
  if bql:find("WHERE meta%(:key%) IS NOT NULL") then
    return {
      rows = {
        { "r1", 1, "2026-12-20", "09:00:00", "Assets:Transit:Suica", 0, "JPY", { { key = "balance_after", value = "1000 JPY" } } },
        { "r2", 2, "2026-12-21", "09:00:00", "Assets:Transit:Suica", 0, "JPY", { { key = "balance_after", value = "800 JPY" } } },
        { "r3", 3, "2026-12-22", "09:00:00", "Assets:Transit:Suica", 0, "JPY", { { key = "balance_after", value = "700 JPY" } } },
        { "r4", 4, "2026-12-23", "09:00:00", "Assets:Transit:Suica", 0, "JPY", { { key = "balance_after", value = "600 JPY" } } },
      },
    }
  elseif bql:find("last%(units%(account_balance%)%)") then
    return {
      rows = {
        { "r1", "Assets:Transit:Suica", { positions = { { units = { number = "1000", currency = "JPY" } } } } },
        { "r2", "Assets:Transit:Suica", { positions = { { units = { number = "900", currency = "JPY" } } } } },
        { "r3", "Assets:Transit:Suica", { positions = { { units = { number = "900", currency = "JPY" } } } } },
        { "r4", "Assets:Transit:Suica", { positions = { { units = { number = "800", currency = "JPY" } } } } },
      },
    }
  elseif bql:find("FROM #entries") then
    return { rows = {} }
  elseif bql:find("flag = 'P'") then
    return { rows = {} }
  elseif bql:find("sum%(number%)") then
    return { rows = {} }
  end
  error("Unexpected query: " .. bql)
end

local out_l1 = M.analyze({})
-- r1: ok, r2: diverged (+100), r3: diverged (+200), r4: carried (+200, suppressed by fallback to "first")
-- Plus 1 BalanceAfterInvalid on plugin for invalid report option -> 3 diagnostics total.
assert(#out_l1.diagnostics == 3, "expected 1 config invalid + 2 diverged diagnostics, got " .. #out_l1.diagnostics)
assert(out_l1.diagnostics[1].kind == "BalanceAfterInvalid" and out_l1.diagnostics[1].target.plugin == true)
assert(out_l1.diagnostics[2].kind == "BalanceAfterMismatch" and out_l1.diagnostics[2].target.txn == "r2")
assert(out_l1.diagnostics[3].kind == "BalanceAfterMismatch" and out_l1.diagnostics[3].target.txn == "r3")
assert(not out_l1.diagnostics[2].message:find("typo or receipt OCR error", 1, true), "diverged->diverged must not emit typo hint")
assert(not out_l1.diagnostics[3].message:find("typo or receipt OCR error", 1, true), "diverged->carried must not emit typo hint")

print("[PASS] All Lua 5.4 unit tests passed!")
