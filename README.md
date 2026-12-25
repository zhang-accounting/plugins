# Zhang Plugins

Official, independently versioned plugins for [Zhang Accounting](https://github.com/zhang-accounting/zhang).

Each plugin in this repository is maintained, tested, and released on its own schedule using Zhang's plugin system.

## Plugins

| Plugin | Version | Type | Minimum Zhang | Description |
| --- | --- | --- | --- | --- |
| [`balance-after`](plugins/balance-after/) | `0.1.0` | Lua `Analyzer` | `>= 0.3.5` (general-ledger analyzers) | Verifies posting-level `balance_after` receipt balances in ledger order and publishes `#balance_after_checks`. |

## Installation

Zhang supports pinned remote HTTPS plugins verified by SHA-256 checksum and cached locally for offline reloads.

Install a released plugin with `zhang plugin install`:

```sh
zhang plugin install \
  https://github.com/zhang-accounting/plugins/releases/download/<plugin>-v<version>/<plugin>-<version>.lua \
  --checksums https://github.com/zhang-accounting/plugins/releases/download/<plugin>-v<version>/SHA256SUMS \
  /path/to/your/ledger
```

For example, to install `balance-after` `0.1.0`:

```sh
zhang plugin install \
  https://github.com/zhang-accounting/plugins/releases/download/balance-after-v0.1.0/balance-after-0.1.0.lua \
  --checksums https://github.com/zhang-accounting/plugins/releases/download/balance-after-v0.1.0/SHA256SUMS \
  /path/to/your/ledger
```

Make sure plugins are enabled in your ledger:

```zhang
option "features.plugin" "true"
```

You can also copy a plugin's `.lua` file directly into your ledger directory (for example `plugins/balance_after.lua`) and load it by relative path:

```zhang
option "features.plugin" "true"

plugin "plugins/balance_after.lua"
```

## Release Convention

Plugins are released independently using tags of the form `<plugin>-v<semver>` (for example, `balance-after-v0.1.0`). Each release attaches:

- `<plugin>-<version>.lua`
- `SHA256SUMS`

## License

Licensed under the [Apache License, Version 2.0](LICENSE).
