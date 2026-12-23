require "./spec_helper"

describe Trigram::Index do
  it "exposes VERSION and TrigramIndex alias" do
    Trigram::VERSION.should eq("0.1.0")
    Trigram::TrigramIndex.should eq(Trigram::Index)
    idx = Trigram::TrigramIndex.new
    idx.byte_size.should eq(Trigram::Index::BYTE_COUNT)
    idx.bit_count.should eq(Trigram::Index::BIT_COUNT)
  end

  it "scales bitmap size adaptively with row count" do
    Trigram::Index.for_rows(0).byte_size.should eq(8_192)
    Trigram::Index.for_rows(500).byte_size.should eq(8_192)
    Trigram::Index.for_rows(2_000).byte_size.should eq(8_192)

    Trigram::Index.for_rows(2_001).byte_size.should eq(32_768)
    Trigram::Index.for_rows(5_000).byte_size.should eq(32_768)
    Trigram::Index.for_rows(16_000).byte_size.should eq(32_768)

    Trigram::Index.for_rows(16_001).byte_size.should eq(65_536)
    Trigram::Index.for_rows(30_000).byte_size.should eq(65_536)
    Trigram::Index.for_rows(65_536).byte_size.should eq(65_536)

    Trigram::Index.for_rows(65_537).byte_size.should eq(131_072)
    Trigram::Index.for_rows(100_000).byte_size.should eq(131_072)

    ti = Trigram::Index.for_rows(5_000)
    ti.bits.size.should eq(32_768)
    ti.bit_count.should eq(32_768 * 8)
  end

  it "rejects invalid non-power-of-two or undersized bitsets" do
    expect_raises(ArgumentError) { Trigram::Index.new(Bytes.new(0)) }
    expect_raises(ArgumentError) { Trigram::Index.new(Bytes.new(32)) }
    expect_raises(ArgumentError) { Trigram::Index.new(Bytes.new(63)) }
    expect_raises(ArgumentError) { Trigram::Index.new(Bytes.new(100)) }
    expect_raises(ArgumentError) { Trigram::Index.new(Bytes.new(192)) }

    # Minimum valid power-of-two size succeeds
    min_idx = Trigram::Index.new(Bytes.new(Trigram::Index::MIN_BYTE_COUNT, 0_u8))
    min_idx.byte_size.should eq(64)
    min_idx.bit_count.should eq(512)
  end

  it "matches ASCII and Unicode substrings case-insensitively and prunes absent patterns" do
    ti = Trigram::Index.for_rows(128)
    ti.add_text("Connection Reset By Peer in Café-ÜBER")
    ti.add_text("Αθήνα — Привет мир — 東京タワー 🚀")

    ti.might_contain?("connection").should be_true
    ti.might_contain?("RESET BY PEER").should be_true
    ti.might_contain?("café-über").should be_true
    ti.might_contain?("CAFÉ-über").should be_true
    ti.might_contain?("αθήνα").should be_true
    ti.might_contain?("привет").should be_true
    ti.might_contain?("東京タワー").should be_true
    ti.might_contain?("🚀").should be_true

    ti.might_contain?("deadlock").should be_false
    ti.might_contain?("nonexistent").should be_false
    ti.might_contain?("ошибка").should be_false
  end

  it "passes through short (<3 byte) queries conservatively even on an empty index" do
    empty = Trigram::Index.for_rows(128)
    ["", "a", "Z", "ab", "XY", "é"].each do |short|
      empty.might_contain?(short).should be_true
      hashes = Trigram::Index.precompute_hashes(short)
      hashes.should be_empty
      empty.might_contain_hashes?(hashes).should be_true
    end

    # Short inputs added via add_* safely do not set bits
    empty.add_text("")
    empty.add_text("a")
    empty.add_text("ab")
    empty.add_bytes("xy".to_slice)
    empty.add_utf8_ptr("hi".to_unsafe, 2)
    empty.add_bytes_ptr("ok".to_unsafe, 2)
    empty.bits.all? { |b| b == 0_u8 }.should be_true
  end

  it "has zero false negatives across ASCII and UTF-8 corpora" do
    rng = Random.new(42_u64)
    ascii_alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-:/ ."
    utf8_docs = [
      "Überraschung im Straßencafé München 2026",
      "Éléphant façade naïve résumé coöperate",
      "Καλώς ήρθατε στην Αθήνα Ελλάδα",
      "Привет из Новосибирска — быстрый поиск",
      "日本語のトリグラム検索エンジンテスト",
      "한국어 트라이그램 인덱스 테스트",
      "Mixed ASCII + UTF-8: Café/Timeout_Error#42 (Москва -> 東京) ✨🔥",
      "İ", # 2-byte UTF-8 char whose downcase expands to 3 UTF-8 bytes
    ]

    ascii_docs = Array(String).new(200) do
      len = rng.rand(12..60)
      String.build(len) do |io|
        len.times { io << ascii_alphabet[rng.rand(ascii_alphabet.size)] }
      end
    end

    all_docs = ascii_docs + utf8_docs
    idx = Trigram::Index.for_rows(all_docs.size)
    all_docs.each { |doc| idx.add_text(doc) }

    all_docs.each do |doc|
      doc_lower = doc.downcase
      chars = doc.chars
      # Check full document in original, lower, and case-folded-equivalent upper forms
      [doc, doc_lower, doc.upcase].each do |variant|
        next unless doc_lower.includes?(variant.downcase)
        idx.might_contain?(variant).should be_true
        idx.might_contain_hashes?(Trigram::Index.precompute_hashes(variant)).should be_true
      end

      # Sample substrings of length 3..12 from every document
      if chars.size >= 3
        5.times do
          sub_len = rng.rand(3..Math.min(12, chars.size))
          start = rng.rand(0..(chars.size - sub_len))
          sub = chars[start, sub_len].join
          [sub, sub.downcase, sub.upcase].each do |variant|
            next unless doc_lower.includes?(variant.downcase)
            idx.might_contain?(variant).should be_true
            idx.might_contain_hashes?(Trigram::Index.precompute_hashes(variant)).should be_true
          end
        end
      end
    end
  end

  it "produces identical bitsets across add_text, add_bytes, add_utf8_ptr, and add_bytes_ptr for ASCII" do
    sample = "ERROR service=Gateway Host=Node-42 Connection Timeout!"
    a = Trigram::Index.new
    b = Trigram::Index.new
    c = Trigram::Index.new
    d = Trigram::Index.new

    a.add_text(sample)
    b.add_bytes(sample.to_slice)
    c.add_utf8_ptr(sample.to_unsafe, sample.bytesize)
    d.add_bytes_ptr(sample.to_unsafe, sample.bytesize)

    a.should eq(b)
    a.should eq(c)
    a.should eq(d)
  end

  it "supports precomputed hashes for fast multi-index probing" do
    ti1 = Trigram::Index.for_rows(128)
    ti1.add_text("upstream redis timeout during handshake in café")
    ti2 = Trigram::Index.for_rows(128)
    ti2.add_text("payment invoice settled cleanly in zürich")
    ti3 = Trigram::Index.for_rows(128)
    ti3.add_text("raft leader election timeout recovered")

    ["TIMEOUT", "handshake", "CAFÉ", "ZÜRICH", "deadlock", "ok"].each do |query|
      hashes = Trigram::Index.precompute_hashes(query)
      [ti1, ti2, ti3].each do |ti|
        ti.might_contain_hashes?(hashes).should eq(ti.might_contain?(query))
      end
    end

    timeout_hashes = Trigram::Index.precompute_hashes("TIMEOUT")
    timeout_hashes.size.should eq(5) # 7 - 2 trigrams
    ti1.might_contain_hashes?(timeout_hashes).should be_true
    ti2.might_contain_hashes?(timeout_hashes).should be_false
    ti3.might_contain_hashes?(timeout_hashes).should be_true
  end

  it "supports associative, commutative, idempotent merge! and clear" do
    a = Trigram::Index.new(Bytes.new(256, 0_u8))
    b = Trigram::Index.new(Bytes.new(256, 0_u8))
    c = Trigram::Index.new(Bytes.new(256, 0_u8))
    a.add_text("crystal search engine")
    b.add_text("trigram skip filter")
    c.add_text("columnar cold storage")

    # Associativity: (a ∪ b) ∪ c == a ∪ (b ∪ c)
    ab_c = Trigram::Index.new(a.bits.dup)
    ab_c.merge!(b).merge!(c)

    b_c = Trigram::Index.new(b.bits.dup)
    b_c.merge!(c)
    a_bc = Trigram::Index.new(a.bits.dup)
    a_bc.merge!(b_c)

    ab_c.should eq(a_bc)

    # Commutativity: a ∪ b == b ∪ a
    ab = Trigram::Index.new(a.bits.dup).merge!(b)
    ba = Trigram::Index.new(b.bits.dup).merge!(a)
    ab.should eq(ba)

    # Idempotency: a ∪ a == a
    aa = Trigram::Index.new(a.bits.dup)
    aa.merge!(aa)
    aa.should eq(a)

    # Merged index contains all inputs
    ab_c.might_contain?("crystal").should be_true
    ab_c.might_contain?("trigram").should be_true
    ab_c.might_contain?("columnar").should be_true

    # Clear resets all bits
    ab_c.clear
    ab_c.bits.all? { |byte| byte == 0_u8 }.should be_true
    ab_c.might_contain?("crystal").should be_false

    # Size mismatch raises ArgumentError
    expect_raises(ArgumentError) do
      a.merge!(Trigram::Index.new(Bytes.new(512, 0_u8)))
    end
  end

  it "preserves exact FNV-1a + SplitMix64 wire format and round-trips cleanly" do
    ti = Trigram::Index.new(Bytes.new(64, 0_u8)) # 512 bits, mask 0x1FF
    ti.add_text("AbC")

    # Independent reference calculation for lowercase "abc" (0x61, 0x62, 0x63)
    h1 = 0xcbf29ce484222325_u64
    {0x61_u64, 0x62_u64, 0x63_u64}.each do |b|
      h1 ^= b
      h1 &*= 0x00000100000001b3_u64
    end
    z = h1 &+ 0x9e3779b97f4a7c15_u64
    z = (z ^ (z >> 30)) &* 0xbf58476d1ce4e5b9_u64
    z = (z ^ (z >> 27)) &* 0x94d049bb133111eb_u64
    h2 = z ^ (z >> 31)

    p1 = (h1 & 511_u64).to_i32
    p2 = (h2 & 511_u64).to_i32

    raw = ti.to_bytes
    raw.size.should eq(4 + 64)
    IO::ByteFormat::LittleEndian.decode(UInt32, raw[0, 4]).should eq(64_u32)

    expected_bits = Bytes.new(64, 0_u8)
    expected_bits[p1 >> 3] |= (1_u8 << (p1 & 7))
    expected_bits[p2 >> 3] |= (1_u8 << (p2 & 7))
    raw[4, 64].should eq(expected_bits)

    # Round-trip via from_bytes
    restored = Trigram::Index.from_bytes(raw)
    restored.should eq(ti)
    restored.bit_count.should eq(512)
    restored.byte_size.should eq(64)
    restored.might_contain?("abc").should be_true
    restored.might_contain?("xyz").should be_false

    # Stream framing via write_to / read_from for multiple indexes back-to-back
    ti2 = Trigram::Index.for_rows(128)
    ti2.add_bytes("vectorized columnar engine".to_slice)

    stream = IO::Memory.new
    ti.write_to(stream)
    ti2.write_to(stream)
    stream.rewind

    r1 = Trigram::Index.read_from(stream)
    r2 = Trigram::Index.read_from(stream)
    r1.should eq(ti)
    r2.should eq(ti2)
    r2.might_contain?("columnar").should be_true
    r2.might_contain?("deadlock").should be_false
  end

  it "rejects malformed and corrupt binary payloads" do
    # Empty payload
    expect_raises(Trigram::Error, /EOF/) do
      Trigram::Index.from_bytes(Bytes.empty)
    end

    # Truncated header (2 bytes)
    expect_raises(Trigram::Error, /EOF/) do
      Trigram::Index.from_bytes(Bytes[1_u8, 2_u8])
    end

    # Zero length
    zero_len = Bytes.new(4, 0_u8)
    expect_raises(Trigram::Error, /Corrupted/) do
      Trigram::Index.from_bytes(zero_len)
    end

    # Undersized power-of-two length (< MIN_BYTE_COUNT)
    small_len = Bytes.new(4 + 32, 0_u8)
    IO::ByteFormat::LittleEndian.encode(32_u32, small_len[0, 4])
    expect_raises(Trigram::Error, /Corrupted/) do
      Trigram::Index.from_bytes(small_len)
    end

    # Oversized power-of-two length (> MAX_BYTE_COUNT)
    huge_len = Bytes.new(4, 0_u8)
    IO::ByteFormat::LittleEndian.encode(262_144_u32, huge_len)
    expect_raises(Trigram::Error, /Corrupted/) do
      Trigram::Index.from_bytes(huge_len)
    end

    # Non-power-of-two length
    bad_len = Bytes.new(4, 0_u8)
    IO::ByteFormat::LittleEndian.encode(1234_u32, bad_len)
    expect_raises(Trigram::Error, /Corrupted/) do
      Trigram::Index.from_bytes(bad_len)
    end

    # Truncated bitmap body
    trunc = Bytes.new(4 + 10, 0_u8)
    IO::ByteFormat::LittleEndian.encode(64_u32, trunc[0, 4])
    expect_raises(Trigram::Error, /EOF/) do
      Trigram::Index.from_bytes(trunc)
    end
  end

  it "stays within expected empirical false-positive rate bounds" do
    rng = Random.new(1337_u64)

    # Populate an 8 KiB (65,536-bit) index using lowercase letters a-m only,
    # guaranteeing queries over n-z are strictly absent (zero true positives).
    present_alphabet = "abcdefghijklm"
    absent_alphabet = "nopqrstuvwxyz"

    ti = Trigram::Index.for_rows(200) # 8 KiB = 65,536 bits
    200.times do
      doc = String.build(16) do |io|
        16.times { io << present_alphabet[rng.rand(present_alphabet.size)] }
      end
      ti.add_text(doc)
    end

    # ~200 * 14 = 2,800 trigrams inserted into 65,536 bits with k = 2:
    # single-bit fill p ~= 1 - exp(-5600/65536) ~= 0.082
    # single-trigram (3-char) FPR ~= p^2 ~= 0.67%
    # 6-char (4-trigram) FPR ~= (p^2)^4 ~= 2e-9
    probes = 10_000
    fp_3char = 0
    fp_6char = 0

    probes.times do
      q3 = String.build(3) { |io| 3.times { io << absent_alphabet[rng.rand(absent_alphabet.size)] } }
      fp_3char += 1 if ti.might_contain?(q3)

      q6 = String.build(6) { |io| 6.times { io << absent_alphabet[rng.rand(absent_alphabet.size)] } }
      fp_6char += 1 if ti.might_contain?(q6)
    end

    fpr_3char = fp_3char.to_f64 / probes
    fpr_6char = fp_6char.to_f64 / probes

    fpr_3char.should be < 0.025 # theoretical ~0.0067
    fpr_6char.should be < 0.001 # theoretical ~2e-9
  end
end
