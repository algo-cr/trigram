module Trigram
  # Base exception raised for trigram index deserialization and format errors.
  class Error < Exception
  end

  # Adaptive power-of-2 bitset (8 KiB .. 128 KiB) indexing lowercase 3-byte
  # trigrams with FNV-1a 64-bit + SplitMix64 double hashing for fast substring,
  # `LIKE`, and skip-index filtering with zero false negatives.
  #
  # ```
  # idx = Trigram::Index.for_rows(1_000)
  # idx.add_text("Connection Reset By Peer in Café-ÜBER")
  # idx.might_contain?("reset by peer") # => true
  # idx.might_contain?("café-über")     # => true
  # idx.might_contain?("deadlock")      # => false
  #
  # hashes = Trigram::Index.precompute_hashes("TIMEOUT")
  # idx.might_contain_hashes?(hashes) # => false
  # ```
  class Index
    # Default bitset width in bits (64 Kbit = 8 KiB).
    BIT_COUNT = 65_536 # default 8 KiB

    # Default bitset size in bytes (8 KiB).
    BYTE_COUNT = BIT_COUNT // 8

    # Minimum permitted bitset size in bytes (64 bytes = 512 bits).
    MIN_BYTE_COUNT = 64

    # Maximum permitted bitset size in bytes (128 KiB = 1 Mbit).
    MAX_BYTE_COUNT = 131_072 # 128 KiB (1 Mbit)

    # Bitmask corresponding to the default `BIT_COUNT` (`BIT_COUNT - 1`).
    BIT_MASK = 0xFFFF_u64

    private FNV_OFFSET_BASIS = 0xcbf29ce484222325_u64
    private FNV_PRIME        = 0x00000100000001b3_u64

    # Underlying raw bitset buffer.
    getter bits : Bytes

    # Number of bits in the index (`bits.size * 8`).
    getter bit_count : Int32
    @bit_mask : UInt64

    # Allocates an `Index` sized adaptively for `row_count` documents:
    # - `<= 2_000` rows: 8 KiB (64 Kbit)
    # - `<= 16_000` rows: 32 KiB (256 Kbit)
    # - `<= 65_536` rows: 64 KiB (512 Kbit)
    # - `> 65_536` rows: 128 KiB (1 Mbit)
    def self.for_rows(row_count : Int32) : Index
      byte_len = if row_count <= 2_000
                   BYTE_COUNT # 8 KiB (64 Kbit)
                 elsif row_count <= 16_000
                   32_768 # 32 KiB (256 Kbit)
                 elsif row_count <= 65_536
                   65_536 # 64 KiB (512 Kbit)
                 else
                   MAX_BYTE_COUNT # 128 KiB (1 Mbit)
                 end
      new(Bytes.new(byte_len, 0_u8))
    end

    # Creates a new `Index` backed by *bits* (defaulting to an empty 8 KiB
    # buffer). Raises `ArgumentError` if `bits.size` is smaller than
    # `MIN_BYTE_COUNT` or is not a power of 2.
    def initialize(@bits : Bytes = Bytes.new(BYTE_COUNT, 0_u8))
      sz = @bits.size
      if sz < MIN_BYTE_COUNT || (sz & (sz - 1)) != 0
        raise ArgumentError.new("TrigramIndex requires a power-of-2 byte size >= #{MIN_BYTE_COUNT}, got #{sz}")
      end
      @bit_count = sz * 8
      @bit_mask = (@bit_count - 1).to_u64
    end

    # Returns the size of the underlying bitset in bytes.
    def byte_size : Int32
      @bits.size
    end

    # Resets all bits in the index to zero.
    def clear : Nil
      @bits.fill(0_u8)
    end

    # Merges *other* into `self` in-place via bitwise OR and returns `self`.
    # Raises `ArgumentError` if the two indexes have different byte sizes.
    def merge!(other : Index) : self
      n = @bits.size
      if n != other.bits.size
        raise ArgumentError.new("TrigramIndex size mismatch: #{n} vs #{other.bits.size}")
      end
      dst = @bits.to_unsafe
      src = other.bits.to_unsafe
      return self if dst == src

      # Power-of-2 size >= 64 bytes guarantees n is a multiple of 64 bytes (8 UInt64 words).
      # 64-bit word OR loop autovectorizes to 128-bit NEON / SSE2 / AVX2 bitwise OR.
      dst64 = dst.as(Pointer(UInt64))
      src64 = src.as(Pointer(UInt64))
      words = n >> 3
      i = 0
      while i < words
        dst64[i] |= src64[i]
        dst64[i + 1] |= src64[i + 1]
        dst64[i + 2] |= src64[i + 2]
        dst64[i + 3] |= src64[i + 3]
        i += 4
      end
      self
    end

    # Returns `true` if *other* has an identical underlying bitset.
    def ==(other : self) : Bool
      @bits == other.bits
    end

    # Indexes all case-folded 3-byte trigrams from UTF-8 *text*.
    # Uses a zero-allocation fast path when *text* is ASCII-only, falling back
    # to full Unicode `.downcase` otherwise.
    def add_text(text : String) : Nil
      if text.ascii_only?
        add_bytes_ptr(text.to_unsafe, text.bytesize)
      else
        lower = text.downcase
        add_bytes_ptr(lower.to_unsafe, lower.bytesize)
      end
    end

    # Indexes all 3-byte trigrams from *bytes* with ASCII case folding.
    def add_bytes(bytes : Bytes) : Nil
      add_bytes_ptr(bytes.to_unsafe, bytes.size)
    end

    # Zero-allocation ASCII fast path for raw UTF-8 pointer *ptr* of length
    # *size*; falls back to full Unicode `.downcase` only if a non-ASCII byte
    # (`>= 0x80`) is encountered.
    @[AlwaysInline]
    def add_utf8_ptr(ptr : Pointer(UInt8), size : Int32) : Nil
      return if size <= 0
      if Index.has_non_ascii_ptr?(ptr, size)
        lower = String.new(Bytes.new(ptr, size)).downcase
        add_bytes_ptr(lower.to_unsafe, lower.bytesize)
      else
        return if size < 3
        add_bytes_ptr(ptr, size)
      end
    end

    # Indexes all 3-byte trigrams from raw byte pointer *ptr* of length *size*
    # with inline ASCII lowercasing. Inputs shorter than 3 bytes are no-ops.
    def add_bytes_ptr(ptr : Pointer(UInt8), size : Int32) : Nil
      return if size < 3
      mask = @bit_mask
      {% if flag?(:big_endian) %}
        bits_ptr = @bits.to_unsafe
        b0 = ascii_lower(ptr[0])
        b1 = ascii_lower(ptr[1])
        i = 2
        while i < size
          b2 = ascii_lower(ptr[i])
          h1 = Index.fnv1a_trigram(b0, b1, b2)
          h2 = Index.splitmix64(h1)
          p1 = (h1 & mask).to_i32!
          p2 = (h2 & mask).to_i32!
          bits_ptr[p1 >> 3] |= (1_u8 << (p1 & 7))
          bits_ptr[p2 >> 3] |= (1_u8 << (p2 & 7))
          b0 = b1
          b1 = b2
          i += 1
        end
      {% else %}
        bits64 = @bits.to_unsafe.as(Pointer(UInt64))
        b0 = ascii_lower(ptr[0])
        b1 = ascii_lower(ptr[1])
        i = 2
        # Unroll by 4 to overlap independent FNV-1a + SplitMix64 hash pipelines
        limit4 = size - 3
        while i < limit4
          b2 = ascii_lower(ptr[i])
          b3 = ascii_lower(ptr[i + 1])
          b4 = ascii_lower(ptr[i + 2])
          b5 = ascii_lower(ptr[i + 3])

          h1a = Index.fnv1a_trigram(b0, b1, b2)
          h1b = Index.fnv1a_trigram(b1, b2, b3)
          h1c = Index.fnv1a_trigram(b2, b3, b4)
          h1d = Index.fnv1a_trigram(b3, b4, b5)

          h2a = Index.splitmix64(h1a)
          h2b = Index.splitmix64(h1b)
          h2c = Index.splitmix64(h1c)
          h2d = Index.splitmix64(h1d)

          p1a = h1a & mask; p2a = h2a & mask
          p1b = h1b & mask; p2b = h2b & mask
          p1c = h1c & mask; p2c = h2c & mask
          p1d = h1d & mask; p2d = h2d & mask

          bits64[p1a >> 6] |= (1_u64 << (p1a & 63_u64))
          bits64[p2a >> 6] |= (1_u64 << (p2a & 63_u64))
          bits64[p1b >> 6] |= (1_u64 << (p1b & 63_u64))
          bits64[p2b >> 6] |= (1_u64 << (p2b & 63_u64))
          bits64[p1c >> 6] |= (1_u64 << (p1c & 63_u64))
          bits64[p2c >> 6] |= (1_u64 << (p2c & 63_u64))
          bits64[p1d >> 6] |= (1_u64 << (p1d & 63_u64))
          bits64[p2d >> 6] |= (1_u64 << (p2d & 63_u64))

          b0 = b4
          b1 = b5
          i += 4
        end
        while i < size
          b2 = ascii_lower(ptr[i])
          h1 = Index.fnv1a_trigram(b0, b1, b2)
          h2 = Index.splitmix64(h1)
          p1 = h1 & mask
          p2 = h2 & mask
          bits64[p1 >> 6] |= (1_u64 << (p1 & 63_u64))
          bits64[p2 >> 6] |= (1_u64 << (p2 & 63_u64))
          b0 = b1
          b1 = b2
          i += 1
        end
      {% end %}
    end

    # Precomputes `{h1, h2}` double-hash pairs for all trigrams in `substring`
    # so the same probe can be evaluated against many indexes without re-hashing.
    def self.precompute_hashes(substring : String) : Array({UInt64, UInt64})
      source = substring.ascii_only? ? substring : substring.downcase
      size = source.bytesize
      return [] of {UInt64, UInt64} if size < 3
      out = Array({UInt64, UInt64}).new(size - 2)
      ptr = source.to_unsafe
      b0 = ascii_lower_byte(ptr[0])
      b1 = ascii_lower_byte(ptr[1])
      i = 2
      while i < size
        b2 = ascii_lower_byte(ptr[i])
        h1 = fnv1a_trigram(b0, b1, b2)
        h2 = splitmix64(h1)
        out << {h1, h2}
        b0 = b1
        b1 = b2
        i += 1
      end
      out
    end

    # Probes the index using precomputed `{h1, h2}` pairs from
    # `.precompute_hashes`. Returns `false` if any trigram is definitely absent,
    # or `true` if all trigrams may be present (or when *hashes* is empty).
    @[AlwaysInline]
    def might_contain_hashes?(hashes : Array({UInt64, UInt64})) : Bool
      len = hashes.size
      return true if len == 0
      hptr = hashes.to_unsafe
      mask = @bit_mask
      {% if flag?(:big_endian) %}
        bits_ptr = @bits.to_unsafe
        i = 0
        while i < len
          h1, h2 = hptr[i]
          p1 = (h1 & mask).to_i32!
          return false if (bits_ptr[p1 >> 3] & (1_u8 << (p1 & 7))) == 0_u8
          p2 = (h2 & mask).to_i32!
          return false if (bits_ptr[p2 >> 3] & (1_u8 << (p2 & 7))) == 0_u8
          i += 1
        end
      {% else %}
        bits64 = @bits.to_unsafe.as(Pointer(UInt64))
        i = 0
        while i < len
          h1, h2 = hptr[i]
          p1 = h1 & mask
          p2 = h2 & mask
          return false if (((bits64[p1 >> 6] >> (p1 & 63_u64)) & (bits64[p2 >> 6] >> (p2 & 63_u64))) & 1_u64) == 0_u64
          i += 1
        end
      {% end %}
      true
    end

    # Returns `false` if *substring* (matched case-insensitively) is definitely
    # absent from the indexed text, or `true` if it may be present. Strings
    # shorter than 3 bytes always return `true`.
    def might_contain?(substring : String) : Bool
      source = substring.ascii_only? ? substring : substring.downcase
      size = source.bytesize
      return true if size < 3
      mask = @bit_mask
      ptr = source.to_unsafe
      {% if flag?(:big_endian) %}
        bits_ptr = @bits.to_unsafe
        b0 = ascii_lower(ptr[0])
        b1 = ascii_lower(ptr[1])
        i = 2
        while i < size
          b2 = ascii_lower(ptr[i])
          h1 = Index.fnv1a_trigram(b0, b1, b2)
          h2 = Index.splitmix64(h1)
          p1 = (h1 & mask).to_i32!
          return false if (bits_ptr[p1 >> 3] & (1_u8 << (p1 & 7))) == 0_u8
          p2 = (h2 & mask).to_i32!
          return false if (bits_ptr[p2 >> 3] & (1_u8 << (p2 & 7))) == 0_u8
          b0 = b1
          b1 = b2
          i += 1
        end
      {% else %}
        bits64 = @bits.to_unsafe.as(Pointer(UInt64))
        b0 = ascii_lower(ptr[0])
        b1 = ascii_lower(ptr[1])
        i = 2
        while i < size
          b2 = ascii_lower(ptr[i])
          h1 = Index.fnv1a_trigram(b0, b1, b2)
          h2 = Index.splitmix64(h1)
          p1 = h1 & mask
          p2 = h2 & mask
          return false if (((bits64[p1 >> 6] >> (p1 & 63_u64)) & (bits64[p2 >> 6] >> (p2 & 63_u64))) & 1_u64) == 0_u64
          b0 = b1
          b1 = b2
          i += 1
        end
      {% end %}
      true
    end

    # Writes the index to *io* as a 4-byte little-endian byte-length prefix
    # followed by the raw bitset bytes.
    def write_to(io : IO) : Nil
      io.write_bytes(@bits.size.to_u32, IO::ByteFormat::LittleEndian)
      io.write(@bits)
    end

    # Serializes the index into a `Bytes` buffer containing a 4-byte
    # little-endian byte-length prefix followed by the raw bitset bytes.
    def to_bytes : Bytes
      n = @bits.size
      buf = Bytes.new(4 + n)
      ptr = buf.to_unsafe
      {% if flag?(:big_endian) %}
        IO::ByteFormat::LittleEndian.encode(n.to_u32, buf[0, 4])
      {% else %}
        ptr.as(Pointer(UInt32)).value = n.to_u32
      {% end %}
      (ptr + 4).copy_from(@bits.to_unsafe, n)
      buf
    end

    # Reads and validates a serialized `Index` from *io* written by `#write_to`.
    # Raises `Trigram::Error` on truncated streams or invalid/non-power-of-2
    # bitset lengths.
    def self.read_from(io : IO) : Index
      byte_len_u = begin
        io.read_bytes(UInt32, IO::ByteFormat::LittleEndian)
      rescue IO::EOFError
        raise Error.new("Unexpected EOF reading TrigramIndex length")
      end
      if byte_len_u < MIN_BYTE_COUNT.to_u32 || byte_len_u > MAX_BYTE_COUNT.to_u32 || (byte_len_u & (byte_len_u - 1_u32)) != 0_u32
        raise Error.new("Corrupted TrigramIndex byte length: #{byte_len_u}")
      end
      byte_len = byte_len_u.to_i32
      bits = Bytes.new(byte_len)
      begin
        io.read_fully(bits)
      rescue IO::EOFError
        raise Error.new("Unexpected EOF reading TrigramIndex bitmap (#{byte_len} bytes expected)")
      end
      new(bits)
    end

    # Zero-copy deserialization directly validating and slicing *bytes* produced
    # by `#to_bytes`. Raises `Trigram::Error` on truncated or invalid payloads.
    def self.from_bytes(bytes : Bytes) : Index
      if bytes.size < 4
        raise Error.new("Unexpected EOF reading TrigramIndex length")
      end
      ptr = bytes.to_unsafe
      byte_len_u = {% if flag?(:big_endian) %}
                     IO::ByteFormat::LittleEndian.decode(UInt32, bytes[0, 4])
                   {% else %}
                     ptr.as(Pointer(UInt32)).value
                   {% end %}
      if byte_len_u < MIN_BYTE_COUNT.to_u32 || byte_len_u > MAX_BYTE_COUNT.to_u32 || (byte_len_u & (byte_len_u - 1_u32)) != 0_u32
        raise Error.new("Corrupted TrigramIndex byte length: #{byte_len_u}")
      end
      byte_len = byte_len_u.to_i32
      if bytes.size - 4 < byte_len
        raise Error.new("Unexpected EOF reading TrigramIndex bitmap (#{byte_len} bytes expected)")
      end
      new(bytes[4, byte_len])
    end

    # :nodoc:
    @[AlwaysInline]
    protected def self.has_non_ascii_ptr?(ptr : Pointer(UInt8), size : Int32) : Bool
      i = 0
      while i + 8 <= size
        if ((ptr + i).as(Pointer(UInt64)).value & 0x8080_8080_8080_8080_u64) != 0_u64
          return true
        end
        i += 8
      end
      while i < size
        return true if ptr[i] >= 0x80_u8
        i += 1
      end
      false
    end

    # :nodoc:
    @[AlwaysInline]
    protected def self.has_non_ascii?(str : String) : Bool
      !str.ascii_only?
    end

    # :nodoc:
    @[AlwaysInline]
    protected def self.fnv1a_trigram(b0 : UInt8, b1 : UInt8, b2 : UInt8) : UInt64
      h = FNV_OFFSET_BASIS
      h ^= b0.to_u64
      h &*= FNV_PRIME
      h ^= b1.to_u64
      h &*= FNV_PRIME
      h ^= b2.to_u64
      h &*= FNV_PRIME
      h
    end

    # :nodoc:
    @[AlwaysInline]
    protected def self.splitmix64(x : UInt64) : UInt64
      z = x &+ 0x9e3779b97f4a7c15_u64
      z = (z ^ (z >> 30)) &* 0xbf58476d1ce4e5b9_u64
      z = (z ^ (z >> 27)) &* 0x94d049bb133111eb_u64
      z ^ (z >> 31)
    end

    @[AlwaysInline]
    private def self.ascii_lower_byte(b : UInt8) : UInt8
      (b &- 65_u8) <= 25_u8 ? (b | 32_u8) : b
    end

    @[AlwaysInline]
    private def ascii_lower(b : UInt8) : UInt8
      (b &- 65_u8) <= 25_u8 ? (b | 32_u8) : b
    end
  end
end
