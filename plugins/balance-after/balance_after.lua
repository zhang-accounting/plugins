-- balance-after: verify posting-level post-transaction balances (such as transit-card receipt balances)
-- against Zhang's running account_balance in ledger order, and publish the #balance_after_checks table.
--
-- Usage in a Zhang ledger:
--
--   option "features.plugin" "true"
--   plugin "plugins/balance_after.lua"
--     meta_key: "balance_after"   ; optional, default "balance_after"
--     report: "first"             ; optional, "first" (default) or "all"
--
--   2026-12-24 08:30:00 * "JR East" "Shinjuku to Tokyo"
--     Assets:Transit:Suica -210 JPY
--       balance_after: "1790 JPY"
--     Expenses:Transport:Train
--
-- Requires Zhang Lua Plugin API v1 with general-ledger analyzer support (empty consumes & open_meta).

local NAME, VERSION = "balance-after", "0.1.0"
local MIN_API_VERSION = 1

local d = zhang.decimal
local ZERO = d("0")
local null = json.null
local fmt, concat, sort = string.format, table.concat, table.sort

-- ---- manifest --------------------------------------------------------------------------------------------------

local function column(name, ty, description)
  return { name = name, type = ty, description = description }
end

local M = {
  name = NAME,
  version = VERSION,
  types = { "Analyzer" },
  analysis_abi = 1,
  namespace = "balance_after",
  consumes = {},
  open_meta = {},
  diagnostics = {
    { kind = "BalanceAfterMismatch" },
    { kind = "BalanceAfterInvalid" },
  },
  tables = {
    {
      name = "checks",
      kind = "records",
      description = "Every posting-level balance_after checkpoint evaluated against the account's exact balance "
        .. "after its transaction completes, in ledger order.",
      order = "published",
      columns = {
        column("date", "date", "Date of the checkpoint transaction."),
        column("time", "str", "Time of day of the checkpoint transaction in the ledger's timezone (HH:MM:SS)."),
        column("txn_id", "str", "UUID of the checkpoint transaction."),
        column("account", "str", "Exact account checked (excluding sub-accounts)."),
        column("commodity", "str", "Commodity (currency) checked."),
        column("expected", "decimal", "Expected balance declared in the posting metadata."),
        column("actual", "decimal", "Actual account balance in the commodity after the transaction completes."),
        column("difference", "decimal", "Exact difference (actual - expected); zero when matching."),
        column("status", "str", "Checkpoint status: 'ok', 'diverged', or 'carried'."),
        column("prev_match_date", "date", "Date of the previous matching checkpoint for this account and commodity, or NULL."),
        column("prev_match_file", "str", "Ledger file of the previous matching checkpoint transaction, or NULL."),
        column("prev_match_line", "int", "1-based line number of the previous matching checkpoint transaction when available, or NULL."),
      },
      wildcard = {
        "date",
        "time",
        "txn_id",
        "account",
        "commodity",
        "expected",
        "actual",
        "difference",
        "status",
        "prev_match_date",
        "prev_match_file",
        "prev_match_line",
      },
    },
  },
}

-- ---- utilities -------------------------------------------------------------------------------------------------

-- Linear-time trim (avoids quadratic backtracking on long inner whitespace).
local function trim(s)
  if type(s) ~= "string" then return "" end
  if s:find("^%s*$") then return "" end
  return (s:match("^%s*(.*%S)"))
end

local function sorted_keys(set)
  local list = {}
  for k in pairs(set) do list[#list + 1] = k end
  sort(list)
  return list
end

local function is_valid_commodity(token)
  if type(token) ~= "string" or token == "" then return false end
  -- Reject whitespace, quotes, or commas; require at least one ASCII letter or non-ASCII UTF-8 byte
  -- so stray numbers like "1234 5678" are not accepted as a commodity.
  if token:find("[%s,\"']") then return false end
  if not token:find("[A-Za-z\128-\255]") then return false end
  return true
end

-- Parse a decimal string that may contain US/standard thousands commas (e.g. "1,234.50", "-500", "+.5").
-- Returns a zhang.decimal value on success, or (nil, reason) on failure.
local function parse_decimal_token(token)
  if type(token) ~= "string" or token == "" then
    return nil, "missing number"
  end
  local sign, body = token:match("^([+-]?)(.+)$")
  if not body or body == "" then
    return nil, "invalid number"
  end
  local clean
  if body:find(",", 1, true) then
    local int_part, frac_part
    if body:find(".", 1, true) then
      int_part, frac_part = body:match("^([^%.]+)%.(%d+)$")
      if not int_part then
        return nil, "invalid decimal fraction"
      end
    else
      int_part = body
    end
    local head, rest = int_part:match("^(%d%d?%d?)(,.+)$")
    if not head then
      return nil, "invalid thousands separator grouping"
    end
    local pos = 1
    while pos <= #rest do
      if not rest:match("^,%d%d%d", pos) then
        return nil, "invalid thousands separator grouping"
      end
      pos = pos + 4
    end
    int_part = int_part:gsub(",", "")
    clean = sign .. int_part .. (frac_part and ("." .. frac_part) or "")
  else
    if not (body:match("^%d+$") or body:match("^%d+%.%d+$") or body:match("^%.%d+$")) then
      return nil, "expected a plain decimal number"
    end
    clean = sign .. body
  end
  local ok, value = pcall(d, clean)
  if not ok then
    return nil, "number out of range or malformed"
  end
  return value, nil
end

-- Parse a balance_after metadata string into (decimal_value, commodity) or (nil, nil, reason).
-- Supports: "1234 JPY", "1,234.50 USD", "-500 JPY", or bare "1234" (inherits posting_currency).
local function parse_balance_value(raw, posting_currency)
  local text = trim(raw)
  if text == "" then
    return nil, nil, "empty value"
  end
  local tokens = {}
  for tok in text:gmatch("%S+") do
    tokens[#tokens + 1] = tok
    if #tokens > 3 then break end
  end
  if #tokens > 2 then
    return nil, nil, "too many tokens"
  end
  local amount, err = parse_decimal_token(tokens[1])
  if not amount then
    return nil, nil, err
  end
  local commodity
  if #tokens == 2 then
    if not is_valid_commodity(tokens[2]) then
      return nil, nil, "invalid commodity " .. fmt("%q", tokens[2])
    end
    commodity = tokens[2]
  else
    if type(posting_currency) == "string" and posting_currency ~= "" then
      commodity = posting_currency
    else
      return nil, nil, "missing commodity"
    end
  end
  return amount, commodity, nil
end

-- Extract the exact balance of `commodity` from a BQL Inventory JSON cell.
-- Missing currencies in an inventory mean a zero balance.
local function inventory_amount(inventory, commodity)
  if type(inventory) ~= "table" or type(inventory.positions) ~= "table" then
    return ZERO
  end
  local total = nil
  for _, pos in ipairs(inventory.positions) do
    local units = pos.units
    if type(units) == "table" and units.currency == commodity and type(units.number) == "string" then
      if total == nil then
        total = d(units.number)
      else
        total = d.add(total, units.number)
      end
    end
  end
  return total or ZERO
end

-- Check whether #entries exposes a `line` column in this Zhang version.
local function entries_has_line_column()
  local ok, schema = pcall(zhang.query_schema)
  if not ok or type(schema) ~= "table" or type(schema.tables) ~= "table" then
    return false
  end
  for _, tbl in ipairs(schema.tables) do
    if tbl.name == "entries" and type(tbl.columns) == "table" then
      for _, col in ipairs(tbl.columns) do
        if col.name == "line" then return true end
      end
      return false
    end
  end
  return false
end

-- Format a transaction label for same-day ordering hints.
local function format_txn_label(txn)
  local parts = {}
  if type(txn.payee) == "string" and txn.payee ~= "" then
    parts[#parts + 1] = txn.payee
  end
  if type(txn.narration) == "string" and txn.narration ~= "" then
    parts[#parts + 1] = txn.narration
  end
  local desc = #parts > 0 and fmt("%q", concat(parts, " | ")) or "another transaction"
  local sign_prefix = d.sign(txn.amount) > 0 and "+" or ""
  return fmt("%s (%s, %s%s %s)", desc, txn.time, sign_prefix, tostring(txn.amount), txn.commodity)
end

-- Format a previous match timestamp and location snippet.
local function format_prev_match(prev)
  local when = prev.date
  if type(prev.time) == "string" and prev.time ~= "" and prev.time ~= "00:00:00" then
    when = when .. " " .. prev.time
  end
  local loc = ""
  if type(prev.file) == "string" and prev.file ~= "" then
    if type(prev.line) == "number" then
      loc = fmt(" (%s:%d)", prev.file, prev.line)
    else
      loc = fmt(" (%s)", prev.file)
    end
  end
  return when .. loc
end

-- ---- config ----------------------------------------------------------------------------------------------------

local function load_config(diagnostics)
  local raw_key = zhang.config("meta_key")
  local meta_key = trim(raw_key)
  if meta_key == "" then
    meta_key = "balance_after"
  end

  local raw_report = zhang.config("report")
  local report = trim(raw_report):lower()
  if report == "" then
    report = "first"
  elseif report ~= "first" and report ~= "all" then
    diagnostics[#diagnostics + 1] = {
      kind = "BalanceAfterInvalid",
      target = { plugin = true },
      message = fmt('Invalid report mode %q (expected "first" or "all"); falling back to "first".', raw_report),
      metas = {
        option = "report",
        raw_value = tostring(raw_report),
      },
    }
    report = "first"
  end

  return {
    meta_key = meta_key,
    report = report,
  }
end

-- ---- batched BQL helpers ---------------------------------------------------------------------------------------

local ID_BATCH_SIZE = 4000
local DATE_BATCH_SIZE = 50

local function query_balances_by_txn(accounts_list, txn_ids)
  local balances = {}
  local accounts_param = zhang.set(accounts_list)
  local bql = "SELECT id, account, last(units(account_balance)) "
    .. "WHERE account IN :accounts AND id IN :ids "
    .. "GROUP BY id, account"

  for start_idx = 1, #txn_ids, ID_BATCH_SIZE do
    local batch = {}
    local end_idx = math.min(start_idx + ID_BATCH_SIZE - 1, #txn_ids)
    for i = start_idx, end_idx do
      batch[#batch + 1] = txn_ids[i]
    end
    local result = zhang.query_params(bql, {
      accounts = accounts_param,
      ids = zhang.set(batch),
    })
    for _, row in ipairs(result.rows) do
      local txn_id, account, inv = row[1], row[2], row[3]
      balances[txn_id .. "\0" .. account] = inv
    end
  end

  return balances
end

local function query_entry_locations(txn_ids)
  local locations = {}
  local has_line = entries_has_line_column()
  local bql = has_line
    and "SELECT id, filename, line FROM #entries WHERE id IN :ids"
    or "SELECT id, filename FROM #entries WHERE id IN :ids"

  for start_idx = 1, #txn_ids, ID_BATCH_SIZE do
    local batch = {}
    local end_idx = math.min(start_idx + ID_BATCH_SIZE - 1, #txn_ids)
    for i = start_idx, end_idx do
      batch[#batch + 1] = txn_ids[i]
    end
    local result = zhang.query_params(bql, { ids = zhang.set(batch) })
    for _, row in ipairs(result.rows) do
      local txn_id = row[1]
      local file = row[2] ~= null and row[2] or nil
      local line = (has_line and row[3] ~= null) and row[3] or nil
      locations[txn_id] = { file = file, line = line }
    end
  end

  return locations
end

local function query_same_day_txns(accounts_list, dates_list)
  -- Map: account .. "\0" .. commodity .. "\0" .. date -> list of { txn_id, seq, time, amount, commodity, payee, narration }
  local by_day = {}
  if #accounts_list == 0 or #dates_list == 0 then
    return by_day
  end
  local accounts_param = zhang.set(accounts_list)

  for start_idx = 1, #dates_list, DATE_BATCH_SIZE do
    local end_idx = math.min(start_idx + DATE_BATCH_SIZE - 1, #dates_list)
    local params = { accounts = accounts_param }
    local placeholders = {}
    for i = start_idx, end_idx do
      local pname = "d" .. (i - start_idx + 1)
      params[pname] = zhang.date(dates_list[i])
      placeholders[#placeholders + 1] = ":" .. pname
    end
    local bql = "SELECT id, seq, date, time, account, currency, sum(number), first(payee), first(narration) "
      .. "WHERE account IN :accounts AND date IN (" .. concat(placeholders, ", ") .. ") "
      .. "GROUP BY id, seq, date, time, account, currency"
    local result = zhang.query_params(bql, params)
    for _, row in ipairs(result.rows) do
      local txn_id, seq, date, time, account, commodity, total, payee, narration =
        row[1], row[2], row[3], row[4], row[5], row[6], row[7], row[8], row[9]
      if type(total) == "string" and type(commodity) == "string" then
        local day_key = account .. "\0" .. commodity .. "\0" .. date
        local list = by_day[day_key]
        if not list then
          list = {}
          by_day[day_key] = list
        end
        list[#list + 1] = {
          txn_id = txn_id,
          seq = seq,
          time = time,
          amount = d(total),
          commodity = commodity,
          payee = payee ~= null and payee or nil,
          narration = narration ~= null and narration or nil,
        }
      end
    end
  end

  for _, list in pairs(by_day) do
    sort(list, function(a, b)
      if a.seq ~= b.seq then return a.seq < b.seq end
      return a.txn_id < b.txn_id
    end)
  end

  return by_day
end

local function query_pad_seqs(accounts_list)
  -- Map: account .. "\0" .. commodity -> sorted list of seq integers for flag='P' padding postings.
  local pads = {}
  if #accounts_list == 0 then
    return pads
  end
  local result = zhang.query_params(
    "SELECT account, currency, seq WHERE account IN :accounts AND flag = 'P'",
    { accounts = zhang.set(accounts_list) }
  )
  for _, row in ipairs(result.rows) do
    local account, commodity, seq = row[1], row[2], row[3]
    if type(account) == "string" and type(commodity) == "string" and type(seq) == "number" then
      local key = account .. "\0" .. commodity
      local list = pads[key]
      if not list then
        list = {}
        pads[key] = list
      end
      list[#list + 1] = seq
    end
  end
  return pads
end

local function has_pad_between(pads_map, account, commodity, after_seq, before_seq)
  local list = pads_map[account .. "\0" .. commodity]
  if not list then return false end
  for _, seq in ipairs(list) do
    if seq > after_seq and seq < before_seq then
      return true
    end
  end
  return false
end

-- Find a same-day transaction on the same (account, commodity, date) whose reordering
-- relative to `cp` would eliminate `cp.difference` without breaking `other`'s own checkpoint
-- or leaving a later checkpoint carrying the same discrepancy.
-- Returns (other_txn, direction) where direction is "after" or "before", or nil.
local function find_same_day_swap(cp, same_day_map, chain, chain_by_txn)
  if cp.status ~= "diverged" then return nil end

  local day_key = cp.account .. "\0" .. cp.commodity .. "\0" .. cp.date
  local list = same_day_map[day_key]
  if not list then return nil end

  local cp_txn_amount = ZERO
  for _, entry in ipairs(list) do
    if entry.txn_id == cp.txn_id then
      cp_txn_amount = entry.amount
      break
    end
  end

  local neg_diff = d.neg(cp.difference)
  for _, other in ipairs(list) do
    if other.txn_id ~= cp.txn_id then
      local direction = nil
      local other_new_actual = nil

      if other.seq < cp.seq and d.cmp(other.amount, cp.difference) == 0 then
        -- `other` is currently before `cp`; moving `other` immediately after `cp` shifts cp's
        -- balance by -other.amount = -difference -> 0, and puts `other` at `cp.actual`.
        direction = "after"
        other_new_actual = cp.actual
      elseif other.seq > cp.seq and d.cmp(other.amount, neg_diff) == 0 then
        -- `other` is currently after `cp`; moving `other` immediately before `cp` shifts cp's
        -- balance by +other.amount = -difference -> 0, and puts `other` at
        -- (cp.actual - cp_txn_amount) + other.amount.
        direction = "before"
        other_new_actual = d.add(d.sub(cp.actual, cp_txn_amount), other.amount)
      end

      if direction then
        -- Guard 1: if `other` also has checkpoint(s) on this (account, commodity),
        -- moving `other` must reconcile `other`'s expected balance too.
        local valid = true
        local other_cps = chain_by_txn[other.txn_id]
        if other_cps then
          for _, ocp in ipairs(other_cps) do
            if d.cmp(other_new_actual, ocp.expected) ~= 0 then
              valid = false
              break
            end
          end
        end

        -- Guard 2: reordering `cp` and `other` does not change the running balance after
        -- max(cp.seq, other.seq). If the next checkpoint after both still carries the exact
        -- same discrepancy, swapping `cp` and `other` cannot be the root cause.
        if valid then
          local max_seq = cp.seq > other.seq and cp.seq or other.seq
          for idx = cp.chain_idx + 1, #chain do
            local nxt = chain[idx]
            if nxt.seq > max_seq then
              if d.cmp(nxt.difference, cp.difference) == 0 then
                valid = false
              end
              break
            end
          end
        end

        if valid then
          return other, direction
        end
      end
    end
  end
  return nil
end

-- ---- analyze ---------------------------------------------------------------------------------------------------

function M.analyze(_input)
  if type(zhang.api_version) ~= "number" or zhang.api_version < MIN_API_VERSION then
    error(fmt("%s requires Zhang Lua Plugin API v%d or newer", NAME, MIN_API_VERSION), 0)
  end

  collectgarbage("generational")

  local diagnostics = {}
  local cfg = load_config(diagnostics)

  -- 1. Find all postings carrying the configured metadata key.
  -- Query `metas` so repeated keys on the same posting (e.g. multi-currency assertions) are preserved.
  local marked = zhang.query_params(
    "SELECT id, seq, date, time, account, posting_index, currency, metas "
      .. "WHERE meta(:key) IS NOT NULL",
    { key = zhang.str(cfg.meta_key) }
  )

  local checkpoints = {}
  local seen_posting = {}
  local account_set = {}
  local txn_id_set = {}

  for _, row in ipairs(marked.rows) do
    local txn_id, seq, date, time, account, posting_index, posting_currency, metas =
      row[1], row[2], row[3], row[4], row[5], row[6], row[7], row[8]
    local posting_key = txn_id .. "\0" .. tostring(posting_index)
    -- Lot-split postings share (id, posting_index) and metadata; process each written posting once.
    if not seen_posting[posting_key] then
      seen_posting[posting_key] = true
      local p_currency = posting_currency ~= null and posting_currency or nil
      local meta_index = 0
      if type(metas) == "table" then
        for _, pair in ipairs(metas) do
          if type(pair) == "table" and pair.key == cfg.meta_key then
            meta_index = meta_index + 1
            local raw = type(pair.value) == "string" and pair.value or ""
            local expected, commodity, err = parse_balance_value(raw, p_currency)
            if not expected then
              diagnostics[#diagnostics + 1] = {
                kind = "BalanceAfterInvalid",
                target = { txn = txn_id },
                message = fmt(
                  'Invalid %s value %q on %s (%s). Expected "<number> <commodity>" or a plain number.',
                  cfg.meta_key,
                  raw,
                  account,
                  err
                ),
                metas = {
                  account = account,
                  meta_key = cfg.meta_key,
                  raw_value = raw,
                  reason = err,
                },
              }
            else
              account_set[account] = true
              txn_id_set[txn_id] = true
              checkpoints[#checkpoints + 1] = {
                txn_id = txn_id,
                seq = seq,
                date = date,
                time = time,
                account = account,
                posting_index = posting_index,
                meta_index = meta_index,
                commodity = commodity,
                expected = expected,
              }
            end
          end
        end
      end
    end
  end

  if #checkpoints == 0 then
    return {
      diagnostics = diagnostics,
      tables = { checks = {} },
    }
  end

  -- Ensure strict ledger order (seq, posting_index, meta_index).
  sort(checkpoints, function(a, b)
    if a.seq ~= b.seq then return a.seq < b.seq end
    if a.posting_index ~= b.posting_index then return a.posting_index < b.posting_index end
    return a.meta_index < b.meta_index
  end)

  local accounts_list = sorted_keys(account_set)
  local txn_ids = sorted_keys(txn_id_set)

  -- 2. Query post-transaction account_balance for all checkpoint (txn_id, account) pairs.
  -- Because `account_balance` accumulates every posting of the account regardless of WHERE,
  -- filtering by `account IN :accounts AND id IN :ids` stays exact while keeping result rows small.
  local balances = query_balances_by_txn(accounts_list, txn_ids)

  -- 3. Query entry locations (file, and line if exposed) for prev_match metadata and messages.
  local locations = query_entry_locations(txn_ids)
  for _, cp in ipairs(checkpoints) do
    local loc = locations[cp.txn_id]
    if loc then
      cp.file = loc.file
      cp.line = loc.line
    end
  end

  -- 4. Group checkpoints into per-(account, commodity) chains and classify status.
  local chains = {}
  for _, cp in ipairs(checkpoints) do
    local chain_key = cp.account .. "\0" .. cp.commodity
    local chain = chains[chain_key]
    if not chain then
      chain = {}
      chains[chain_key] = chain
    end
    chain[#chain + 1] = cp
  end

  local mismatch_accounts = {}
  local mismatch_dates = {}
  local typo_candidate_accounts = {}
  local chains_by_txn = {}

  for chain_key, chain in pairs(chains) do
    local prev_diff = ZERO
    local prev_match = nil
    local by_txn = {}
    chains_by_txn[chain_key] = by_txn

    for i = 1, #chain do
      local cp = chain[i]
      cp.chain_key = chain_key
      cp.chain_idx = i
      local list_for_txn = by_txn[cp.txn_id]
      if not list_for_txn then
        list_for_txn = {}
        by_txn[cp.txn_id] = list_for_txn
      end
      list_for_txn[#list_for_txn + 1] = cp

      local inv = balances[cp.txn_id .. "\0" .. cp.account]
      local actual = inventory_amount(inv, cp.commodity)
      local diff = d.sub(actual, cp.expected)

      cp.actual = actual
      cp.difference = diff
      cp.prev_match = prev_match

      if d.is_zero(diff) then
        cp.status = "ok"
        prev_diff = ZERO
        prev_match = {
          date = cp.date,
          time = cp.time,
          file = cp.file,
          line = cp.line,
        }
      else
        if d.cmp(diff, prev_diff) ~= 0 then
          cp.status = "diverged"
          cp.should_report = true
        else
          cp.status = "carried"
          cp.should_report = (cfg.report == "all")
        end
        prev_diff = diff
      end
    end

    -- Detect suspected single-point receipt typo/OCR error: diverged followed immediately by ok.
    for i = 1, #chain do
      local cp = chain[i]
      if cp.should_report then
        mismatch_accounts[cp.account] = true
        mismatch_dates[cp.date] = true
        if cp.status == "diverged" and chain[i + 1] and chain[i + 1].status == "ok" then
          cp.next_match = chain[i + 1]
          typo_candidate_accounts[cp.account] = true
        end
      end
    end
  end

  -- 5. Only if there are reported mismatches, query same-day transactions (for ordering-swap hints)
  -- and padding transactions (to avoid misdiagnosing pad-reconciled gaps as single-point typos).
  local same_day_map = query_same_day_txns(sorted_keys(mismatch_accounts), sorted_keys(mismatch_dates))
  local pad_seqs_map = query_pad_seqs(sorted_keys(typo_candidate_accounts))

  -- 6. Build diagnostics and #balance_after_checks rows in ledger order.
  local rows = {}
  for i = 1, #checkpoints do
    local cp = checkpoints[i]
    local prev = cp.prev_match

    rows[i] = {
      cp.date,
      cp.time,
      cp.txn_id,
      cp.account,
      cp.commodity,
      tostring(cp.expected),
      tostring(cp.actual),
      tostring(cp.difference),
      cp.status,
      prev and prev.date or null,
      (prev and prev.file) or null,
      (prev and prev.line) or null,
    }

    if cp.should_report then
      local abs_diff = d.abs(cp.difference)
      local dir_word = d.sign(cp.difference) > 0 and "over" or "short"
      local msg = fmt(
        "%s is %s %s after this transaction, but %s expects %s %s (%s %s %s).",
        cp.account,
        tostring(cp.actual),
        cp.commodity,
        cfg.meta_key,
        tostring(cp.expected),
        cp.commodity,
        tostring(abs_diff),
        cp.commodity,
        dir_word
      )
      if prev then
        msg = msg .. " Last matched on " .. format_prev_match(prev) .. "."
      end
      if cp.status == "carried" then
        msg = msg .. " This discrepancy carried over from an earlier divergence."
      end

      local swap_txn, swap_dir = find_same_day_swap(
        cp,
        same_day_map,
        chains[cp.chain_key],
        chains_by_txn[cp.chain_key]
      )
      if swap_txn then
        msg = msg .. fmt(
          " Hint: moving same-day transaction %s %s this transaction would reconcile the balance (adjust timestamps/seconds if order is swapped).",
          format_txn_label(swap_txn),
          swap_dir
        )
      elseif cp.next_match and not has_pad_between(pad_seqs_map, cp.account, cp.commodity, cp.seq, cp.next_match.seq) then
        msg = msg .. fmt(
          " Hint: the next checkpoint on %s matches the ledger balance, so this %s value may be a typo or receipt OCR error.",
          cp.next_match.date,
          cfg.meta_key
        )
      end

      local diag_metas = {
        account = cp.account,
        commodity = cp.commodity,
        expected = tostring(cp.expected),
        actual = tostring(cp.actual),
        difference = tostring(cp.difference),
        status = cp.status,
      }
      if prev then
        diag_metas.prev_match_date = prev.date
        if prev.file then diag_metas.prev_match_file = prev.file end
        if prev.line then diag_metas.prev_match_line = tostring(prev.line) end
      end

      diagnostics[#diagnostics + 1] = {
        kind = "BalanceAfterMismatch",
        target = { txn = cp.txn_id },
        message = msg,
        metas = diag_metas,
      }
    end
  end

  return {
    diagnostics = diagnostics,
    tables = {
      checks = rows,
    },
  }
end

return M
