# trigram

Pure-Crystal, zero-dependency adaptive trigram skip-index (8 KiB..128 KiB power-of-2 bitset) with FNV-1a 64-bit + SplitMix64 double hashing for fast case-insensitive substring and `LIKE` skip-filtering.

## Features

- **Adaptive power-of-2 sizing (`Trigram::Index.for_rows`):** Automatically selects 8 KiB (<= 2K rows), 32 KiB (<= 16K rows), 64 KiB (<= 65K rows), or 128 KiB (> 65K rows) bitsets.
- **Zero-allocation ASCII fast path with Unicode case folding:** Scans ASCII buffers directly without heap allocation and falls back to full Unicode `.downcase` when non-ASCII UTF-8 bytes are present.
- **Precomputed query hashes (`precompute_hashes` / `might_contain_hashes?`):** Hash a substring once and probe across thousands of segment indexes without re-hashing.
- **Composable bitsets (`merge!`, `clear`):** Associative, commutative bitwise-OR merging for shard/partition rollups.
- **Compact binary wire format (`to_bytes`/`from_bytes`, `write_to`/`read_from`):** 4-byte little-endian length prefix followed by the raw bitset, with strict power-of-2 bounds and EOF validation.

## Installation

Add this to your application's `shard.yml`:

```yaml
dependencies:
  trigram:
    github: algo-cr/trigram
    version: ~> 1.0.0
```

Zero third-party shard dependencies — uses Crystal stdlib only.

## Quick Example

```crystal
require "trigram"

idx = Trigram::Index.for_rows(1_000)
idx.add_text("Connection Reset By Peer in Café-ÜBER")

idx.might_contain?("reset by peer") # => true
idx.might_contain?("café-über")     # => true
idx.might_contain?("deadlock")      # => false

# Precompute hashes once to probe many indexes
hashes = Trigram::Index.precompute_hashes("TIMEOUT")
idx.might_contain_hashes?(hashes)   # => false

# Binary serialization
raw = idx.to_bytes
restored = Trigram::Index.from_bytes(raw)
```

## Testing & Benchmarking

```bash
crystal tool format --check src spec bench
crystal spec
crystal spec -Dexecution_context
crystal run --release -Dexecution_context bench/benchmark.cr
crystal run --release -Dexecution_context bench/benchmark.cr -- --json
```

## License

MIT — see [LICENSE](LICENSE).
