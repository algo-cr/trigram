require "./trigram/index"

# Pure-Crystal, zero-dependency adaptive trigram skip-index (8 KiB..128 KiB
# power-of-2 bitset) for fast case-insensitive substring and `LIKE` filtering.
#
# ```
# require "trigram"
#
# idx = Trigram::Index.for_rows(1_000)
# idx.add_text("Connection Reset By Peer")
# idx.might_contain?("reset by peer") # => true
# idx.might_contain?("deadlock")      # => false
# ```
module Trigram
  # Current shard version.
  VERSION = "0.1.0"

  # Ergonomic alias for `Trigram::Index`.
  alias TrigramIndex = Index
end
