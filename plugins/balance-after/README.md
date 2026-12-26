# balance-after

A Zhang Lua `Analyzer` plugin that verifies post-transaction account balances recorded as posting metadata (such as residual balances printed on Japanese IC transit card receipts: Suica, PASMO, ICOCA, etc.).

Unlike standalone `balance` directives—which are evaluated at a timestamp and can cause false positives when multiple transactions share the same date or minute—`balance-after` anchors every check to the exact position of its transaction in ledger order using Zhang's running `account_balance`.

## Requirements

- Zhang `>= 0.3.5` (or a build containing general-ledger analyzer support where analyzers with empty `consumes` and `open_meta` run automatically).
  - **Important:** Zhang `0.3.4` and earlier **silently skip** analyzers whose `consumes` and `open_meta` are empty, producing 0 rows in `#balance_after_checks` and 0 errors even when mismatches exist. After enabling the plugin, verify it is active by running:
    ```sql
    SELECT count(*) FROM #balance_after_checks
    ```
    which should return a non-zero count once at least one posting has `balance_after` metadata.
- `option "features.plugin" "true"` enabled in the ledger.
- Runs under Zhang's default `--plugins read` policy (no network, file, or write permissions needed).

## Installation

### Remote HTTPS plugin (recommended)

Install a pinned release directly into your ledger with SHA-256 verification:

```sh
zhang plugin install \
  https://github.com/zhang-accounting/plugins/releases/download/balance-after-v0.1.0/balance-after-0.1.0.lua \
  --checksums https://github.com/zhang-accounting/plugins/releases/download/balance-after-v0.1.0/SHA256SUMS \
  /path/to/your/ledger
```

### Local file

Copy `balance_after.lua` into your ledger directory (for example `plugins/balance_after.lua`) and declare it:

```zhang
option "features.plugin" "true"

plugin "plugins/balance_after.lua"
```

## Usage

Attach `balance_after` metadata at the **posting level** (second-level indentation directly under the posting—4 spaces in standard formatting) wherever your receipt or statement shows the remaining balance after that transaction. Writing `balance_after` at the transaction level (first-level indentation) is ignored because it does not identify which posting's account is being checked.

```zhang
option "features.plugin" "true"
plugin "plugins/balance_after.lua"

2026-12-23 00:00:00 open Assets:Transit:Suica JPY
2026-12-23 00:00:00 open Expenses:Transport:Train JPY
2026-12-23 00:00:00 open Equity:Opening JPY

2026-12-23 09:00:00 * "Initial load"
  Assets:Transit:Suica 2000 JPY
    balance_after: "2000 JPY"
  Equity:Opening

2026-12-24 08:30:00 * "JR East" "Shinjuku to Tokyo"
  Assets:Transit:Suica -210 JPY
    balance_after: "1790 JPY"
  Expenses:Transport:Train
```

### Supported Value Formats

- `"1790 JPY"` — number and explicit commodity (recommended, unambiguous for multi-currency accounts)
- `"1,234.50 USD"` — thousands commas and decimals are accepted
- `"-500 JPY"` — negative balances
- `"1790"` — bare number without commodity automatically inherits the posting's own commodity

Malformed values (non-numeric text, invalid thousands grouping, or missing commodity when unavailable) emit a `BalanceAfterInvalid` diagnostic on the transaction.

## Configuration

Configure the plugin using metadata on its `plugin` directive:

```zhang
plugin "plugins/balance_after.lua"
  meta_key: "balance_after"
  report: "first"
```

| Option | Default | Description |
| --- | --- | --- |
| `meta_key` | `"balance_after"` | Posting metadata key inspected for expected post-transaction balances. |
| `report` | `"first"` | Diagnostic reporting mode: `"first"` reports only checkpoints where the discrepancy changes (`diverged`), suppressing duplicate noise on later checkpoints with the same carried-over offset (`carried`); `"all"` reports every non-zero checkpoint. |

## How Discrepancies Are Classified

Checkpoints are grouped by `(account, commodity)` and evaluated in ledger order (`seq`, then `posting_index`):

- **`ok`**: `actual - expected == 0`. Never reported as an error.
- **`diverged`**: `difference != 0` and `difference != previous_difference`. Always reported as `BalanceAfterMismatch`.
- **`carried`**: `difference != 0` and `difference == previous_difference`. Recorded in `#balance_after_checks`, suppressed in diagnostics under `report: "first"`, and reported under `report: "all"`.

### Smart Diagnostic Hints

- **Last matching checkpoint**: Mismatch messages include the date (and location when available) of the last `ok` checkpoint, narrowing down the exact window where a missing or erroneous entry occurred.
- **Same-day order swap**: If the discrepancy matches another transaction on the same account, commodity, and date (so moving it before or after the failing transaction eliminates the difference), the diagnostic names that transaction and suggests adjusting timestamps/seconds.
- **Suspected single-point typo / OCR error**: If a `diverged` checkpoint is immediately followed by an `ok` checkpoint (with no same-day swap explaining it and no `pad` transaction reconciling the gap in between), the diagnostic hints that the `balance_after` value itself may have a typo or receipt OCR mistake.

## Querying `#balance_after_checks`

Every evaluated checkpoint (including `ok`, `diverged`, and `carried`) is published to the `#balance_after_checks` BQL table:

```sql
-- Inspect all checkpoints
SELECT * FROM #balance_after_checks

-- Inspect only non-matching checkpoints
SELECT date, time, account, commodity, expected, actual, difference, status, prev_match_date
FROM #balance_after_checks
WHERE status != 'ok'
```

### Columns

| Column | Type | Description |
| --- | --- | --- |
| `date` | `date` | Transaction date (`YYYY-MM-DD`). |
| `time` | `str` | Transaction time of day (`HH:MM:SS`). |
| `txn_id` | `str` | Transaction UUID. |
| `account` | `str` | Exact account checked (excluding sub-accounts). |
| `commodity` | `str` | Commodity checked. |
| `expected` | `decimal` | Declared balance from metadata. |
| `actual` | `decimal` | Actual ledger account balance after the transaction completes. |
| `difference` | `decimal` | Exact `actual - expected`. |
| `status` | `str` | `'ok'`, `'diverged'`, or `'carried'`. |
| `prev_match_date` | `date` | Date of the previous `'ok'` checkpoint, or `NULL`. |
| `prev_match_file` | `str` | File of the previous `'ok'` checkpoint transaction, or `NULL`. |
| `prev_match_line` | `int` | 1-based line number of the previous `'ok'` checkpoint when exposed by BQL, or `NULL`. |

## Same-Day Transactions & Dateless Top-Ups

- **Multiple timed transactions on the same day** (`08:30`, `12:10`, `19:00`): ordered by time and checked accurately after each transaction.
- **Multiple dateless transactions on the same day** (all `00:00:00`) or **multiple transactions within the same minute**: Zhang preserves file order, so checks pass as long as file order matches real chronological order.
- **Dateless top-up mixed with timed purchases**: A dateless entry sorts at `00:00:00`, ahead of timed entries on the same day. If the top-up actually occurred after a morning purchase, both checkpoints will fail and `balance-after` will emit a same-day order-swap hint. Add an explicit time (even adjusting seconds when receipts only show minutes) to place the top-up in its true chronological slot.
- **Multiple postings to the same account in one transaction**: Checked against the account's final balance once the entire transaction has posted.
- **Padding (`pad` / `balance ... with pad`)**: Because analyzers run after padding, subsequent checkpoints automatically reflect padded balances.

## Beancount Compatibility

`balance-after` works on `.bean` ledgers loaded by **Zhang**, following Beancount's posting metadata attachment rules and day ordering. Note that native Python Beancount (`bean-check`) treats every `plugin` directive as a Python module import and will reject `plugin "plugins/balance_after.lua"`, so ledgers declaring this plugin are intended to be checked with Zhang rather than `bean-check`.

## Diagnostics Reference

| `kind` | Target | Meaning |
| --- | --- | --- |
| `BalanceAfterMismatch` | Transaction (`txn_id`) | Ledger balance after the transaction differs from the declared `balance_after` value. Custom metas include `account`, `commodity`, `expected`, `actual`, `difference`, `status`, and optional `prev_match_*`. |
| `BalanceAfterInvalid` | Transaction or plugin directive | Metadata value cannot be parsed as a valid decimal/commodity, or `report` config option is invalid. |
