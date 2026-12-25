# Changelog

All notable changes to the `balance-after` plugin will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.1.0] - 2026-12-26

### Added

- Initial release of `balance-after` Lua `Analyzer` plugin for Zhang (`analysis_abi = 1`).
- Exact post-transaction balance verification via `account_balance` and `zhang.decimal` arithmetic (no floating-point rounding).
- Support for explicit commodities (`"1234 JPY"`), thousands commas (`"1,234.50 USD"`), negative amounts (`"-500 JPY"`), bare numbers inheriting the posting commodity (`"1234"`), and `BalanceAfterInvalid` diagnostics for malformed values.
- Per-`(account, commodity)` checkpoint chaining with `ok`, `diverged`, and `carried` classification and configurable `report` mode (`"first"` default, `"all"` optional) plus configurable `meta_key`.
- Smart diagnostic hints for same-day transaction ordering swaps and suspected single-point receipt typos/OCR errors, plus previous matching checkpoint references.
- `#balance_after_checks` BQL query table publishing all evaluated checkpoints in ledger order.
- Full Beancount (`.bean`) dialect compatibility and end-to-end integration test suite.
