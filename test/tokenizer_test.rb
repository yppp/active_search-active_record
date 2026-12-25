require "test_helper"

class TokenizerTest < ActiveSearchActiveRecordTest
  test "normalizes NFKC and case" do
    tokens = ActiveSearchActiveRecord::Tokenizer.tokenize("ＲＵＢＹ Ruby")
    assert_equal %w[ruby ruby], tokens.map(&:term)
    assert_equal [ 0, 1 ], tokens.map(&:position)
  end

  test "keeps internal punctuation only between alphanumerics" do
    tokens = ActiveSearchActiveRecord::Tokenizer.tokenize("ruby-on_rails.rb")
    assert_equal %w[ruby-on_rails.rb], tokens.map(&:term)
  end

  test "indexes CJK unigrams and bigrams" do
    tokens = ActiveSearchActiveRecord::Tokenizer.tokenize("全文検索")
    assert_equal %w[全 文 検 索 全文 文検 検索], tokens.map(&:term)
    assert_equal [ 0, 1, 2, 3, 0, 1, 2 ], tokens.map(&:position)
  end

  test "mixed text advances positions by token unit" do
    tokens = ActiveSearchActiveRecord::Tokenizer.tokenize("Ruby 検索 index")
    assert_equal [ "ruby", "検", "索", "検索", "index" ], tokens.map(&:term)
    assert_equal [ 0, 1, 2, 1, 3 ], tokens.map(&:position)
  end

  test "query uses one CJK character as a unigram" do
    assert_equal [ "検" ], ActiveSearchActiveRecord::Tokenizer.query_terms("検")
  end

  test "query uses CJK bigrams for a run" do
    assert_equal [ "全文", "文検", "検索" ], ActiveSearchActiveRecord::Tokenizer.query_terms("全文検索")
  end

  test "tokenizes non-Latin non-CJK Unicode scripts without splitting combining marks or katakana prolonged mark" do
    tokens = ActiveSearchActiveRecord::Tokenizer.tokenize("Привет Ελλάδα مرحبا שלום हिन्दी สวัสดี")
    assert_equal %w[привет ελλάδα مرحبا שלום हिन्दी สวัสดี], tokens.map(&:term)
    assert_equal [ 0, 1, 2, 3, 4, 5 ], tokens.map(&:position)

    kana_tokens = ActiveSearchActiveRecord::Tokenizer.tokenize("データベース")
    refute_includes kana_tokens.map(&:term), "ー"
  end

  test "field length counts words plus CJK characters" do
    assert_equal 5, ActiveSearchActiveRecord::Tokenizer.field_length("Ruby 全文検索")
  end

  test "tokenizes large CJK and non-CJK runs in linear time" do
    cjk_started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    cjk_tokens = ActiveSearchActiveRecord::Tokenizer.tokenize("漢" * 50_000)
    cjk_elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - cjk_started

    assert_equal 99_999, cjk_tokens.length
    assert_operator cjk_elapsed, :<, 2.0, "Expected 50k CJK chars to tokenize in <2s, took #{cjk_elapsed.round(3)}s"

    emoji_started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    emoji_tokens = ActiveSearchActiveRecord::Tokenizer.tokenize(("🔥" * 50_000) + "ruby")
    emoji_elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - emoji_started

    assert_equal 50_001, emoji_tokens.length
    assert_equal "🔥", emoji_tokens.first.term
    assert_equal "ruby", emoji_tokens.last.term
    assert_equal 50_000, emoji_tokens.last.position
    assert_operator emoji_elapsed, :<, 2.0, "Expected 50k emoji chars to tokenize in <2s, took #{emoji_elapsed.round(3)}s"
  end

  test "query parser preserves phrase positions, ignores empty quotes, and NFKC-normalizes prefixes" do
    parser = ActiveSearchActiveRecord::QueryParser.new

    space_phrase = parser.parse('"全文 検索"')
    assert_equal 1, space_phrase.length
    assert_equal %w[全文 検索], space_phrase.first.terms
    assert_equal [ 0, 2 ], space_phrase.first.positions

    mixed_phrase = parser.parse('"全文検索 ruby"')
    assert_equal 1, mixed_phrase.length
    assert_equal %w[全文 文検 検索 ruby], mixed_phrase.first.terms
    assert_equal [ 0, 1, 2, 4 ], mixed_phrase.first.positions

    empty_phrase = parser.parse('ruby ""')
    assert_equal 1, empty_phrase.length
    assert_equal [ "ruby" ], empty_phrase.first.terms
    refute empty_phrase.first.phrase

    prefix = parser.parse("ＲＵＢ*")
    assert_equal 1, prefix.length
    assert prefix.first.prefix
    assert_equal [ "rub" ], prefix.first.terms

    repeated_star = parser.parse("foo**")
    assert_equal 1, repeated_star.length
    assert repeated_star.first.prefix
    assert_equal [ "foo" ], repeated_star.first.terms

    leading_symbol = parser.parse("(prog*")
    assert_equal 1, leading_symbol.length
    assert leading_symbol.first.prefix
    assert_equal [ "prog" ], leading_symbol.first.terms

    trailing_symbol = parser.parse("prog)*")
    assert_equal 1, trailing_symbol.length
    refute trailing_symbol.first.prefix
    assert_equal [ "prog" ], trailing_symbol.first.terms

    split_prefix = parser.parse("ruby/prog*")
    assert_equal 1, split_prefix.length
    assert split_prefix.first.prefix
    assert_equal %w[ruby prog], split_prefix.first.terms

    cjk_prefix = parser.parse("全文検索*")
    assert_equal 1, cjk_prefix.length
    assert cjk_prefix.first.prefix
    assert_equal %w[全文 文検 検索], cjk_prefix.first.terms

    assert_empty parser.parse("***")

    repeated = ('"alpha beta" ' * 2_000)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    parsed = parser.parse(repeated)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    assert_equal 2_000, parsed.length
    assert_operator elapsed, :<, 1.0, "Expected 2k phrases to parse in <1s, took #{elapsed.round(3)}s"
  end

  test "tokenizes emoji grapheme clusters as single-position tokens" do
    samples = "🔥 👍 👍🏽 👨‍👩‍👧‍👦 👩‍💻 🏳️‍🌈 🏴󠁧󠁢󠁳󠁣󠁴󠁿 🇯🇵 🇺🇸 1️⃣ #️⃣ *️⃣ ❤️ ❤"
    tokens = ActiveSearchActiveRecord::Tokenizer.tokenize(samples)
    expected = %w[🔥 👍 👍🏽 👨‍👩‍👧‍👦 👩‍💻 🏳️‍🌈 🏴󠁧󠁢󠁳󠁣󠁴󠁿 🇯🇵 🇺🇸 1️⃣ #️⃣ *️⃣ ❤️ ❤]
    assert_equal expected, tokens.map(&:term)
    assert_equal (0...expected.length).to_a, tokens.map(&:position)

    # Adjacent flags, keycaps next to digits, and fullwidth keycaps normalize cleanly.
    adjacent = ActiveSearchActiveRecord::Tokenizer.tokenize("🇯🇵🇺🇸 21️⃣ １️⃣2 foo-1️⃣ 1️⃣-foo")
    assert_equal %w[🇯🇵 🇺🇸 2 1️⃣ 1️⃣ 2 foo 1️⃣ 1️⃣ foo], adjacent.map(&:term)
    assert_equal (0...10).to_a, adjacent.map(&:position)

    # Non-emoji pictographs, lone regional indicators, and lone skin-tone modifiers are skipped.
    ignored = ActiveSearchActiveRecord::Tokenizer.tokenize("★ ♪ → ✓ 🇯 🏽 a\u20E3")
    assert_equal [ "a\u20E3" ], ignored.map(&:term)

    # tokenize_from and tokenize_elements preserve offsets and inter-element position gaps.
    from_tokens, end_pos = ActiveSearchActiveRecord::Tokenizer.new.tokenize_from("🔥 👨‍👩‍👧‍👦", offset: 3)
    assert_equal %w[🔥 👨‍👩‍👧‍👦], from_tokens.map(&:term)
    assert_equal [ 3, 4 ], from_tokens.map(&:position)
    assert_equal 5, end_pos

    elem_tokens = ActiveSearchActiveRecord::Tokenizer.tokenize_elements([ "👍🏽", "🇯🇵 ruby" ])
    assert_equal %w[👍🏽 🇯🇵 ruby], elem_tokens.map(&:term)
    assert_equal [ 0, 2, 3 ], elem_tokens.map(&:position)
  end

  test "field length counts each emoji grapheme cluster as one" do
    assert_equal 7, ActiveSearchActiveRecord::Tokenizer.field_length("Ruby 🔥 👍🏽 👨‍👩‍👧‍👦 🇯🇵 1️⃣ 検")
    assert_equal 5, ActiveSearchActiveRecord::Tokenizer.field_length("全文🔥検索")
  end

  test "query parser handles emoji phrases and keeps trailing * after emoji exact" do
    parser = ActiveSearchActiveRecord::QueryParser.new

    jp_phrase = parser.parse('"全文🔥検索"')
    assert_equal 1, jp_phrase.length
    assert jp_phrase.first.phrase
    assert_equal %w[全文 🔥 検索], jp_phrase.first.terms
    assert_equal [ 0, 2, 3 ], jp_phrase.first.positions

    spaced_phrase = parser.parse('"全文 🔥 検索"')
    assert_equal %w[全文 🔥 検索], spaced_phrase.first.terms
    assert_equal [ 0, 2, 3 ], spaced_phrase.first.positions

    [ "🔥*", "1️⃣*", "*️⃣*", "ruby🔥*", "全文🔥*" ].each do |query|
      clause = parser.parse(query).first
      refute clause.prefix, "expected #{query.inspect} to be treated as exact (prefix: false)"
    end

    emoji_then_prefix = parser.parse("🔥ruby*").first
    assert emoji_then_prefix.prefix
    assert_equal %w[🔥 ruby], emoji_then_prefix.terms

    emoji_then_cjk_prefix = parser.parse("🔥全文*").first
    assert emoji_then_cjk_prefix.prefix
    assert_equal %w[🔥 全文], emoji_then_cjk_prefix.terms
  end

  test "ignores standalone combining marks and variation selectors while preserving NFD and IVS CJK" do
    # Standalone marks, non-emoji symbols + VS16, and punctuation + mark yield no tokens.
    [ "\u0301", "\uFE0F", "\u{E0100}", "\u20E3", "!\u0301", "★\uFE0F", "✓\uFE0F" ].each do |input|
      assert_empty ActiveSearchActiveRecord::Tokenizer.tokenize(input), "expected no tokens for #{input.inspect}"
      assert_equal 0, ActiveSearchActiveRecord::Tokenizer.field_length(input)
      assert_empty ActiveSearchActiveRecord::QueryParser.new.parse(input)
    end

    # Leading mark before a word does not attach to the word; NFD and base+mark stay intact.
    assert_equal [ "abc" ], ActiveSearchActiveRecord::Tokenizer.tokenize("\u0301abc").map(&:term)
    assert_equal %w[foo bar], ActiveSearchActiveRecord::Tokenizer.tokenize("foo-\u0301bar").map(&:term)
    assert_equal [ "café" ], ActiveSearchActiveRecord::Tokenizer.tokenize("cafe\u0301").map(&:term)
    assert_equal [ "x\u0301" ], ActiveSearchActiveRecord::Tokenizer.tokenize("x\u0301").map(&:term)
    assert_equal [ "a\u20E3" ], ActiveSearchActiveRecord::Tokenizer.tokenize("a\u20E3").map(&:term)
    assert_equal [ "a" ], ActiveSearchActiveRecord::Tokenizer.tokenize("a\uFE0F").map(&:term)

    # Emoji sequences with VS16 stay distinct emoji tokens and never emit bare U+FE0F.
    [ "❤️", "☀️", "⚠️" ].each do |emoji|
      tokens = ActiveSearchActiveRecord::Tokenizer.tokenize(emoji)
      assert_equal [ emoji ], tokens.map(&:term)
      assert_equal [ 0 ], tokens.map(&:position)
      assert_equal 1, ActiveSearchActiveRecord::Tokenizer.field_length(emoji)
    end

    # IVS/SVS variation selectors inside CJK runs do not split bigrams or inflate field_length.
    ivs = "葛\u{E0100}飾"
    ivs_tokens = ActiveSearchActiveRecord::Tokenizer.tokenize(ivs)
    assert_equal [ "葛", "飾", "葛飾" ], ivs_tokens.map(&:term)
    assert_equal [ 0, 1, 0 ], ivs_tokens.map(&:position)
    assert_equal 2, ActiveSearchActiveRecord::Tokenizer.field_length(ivs)
    assert_includes ActiveSearchActiveRecord::Tokenizer.query_terms(ivs), "葛飾"

    svs = "葛\uFE01飾"
    assert_equal [ "葛", "飾", "葛飾" ], ActiveSearchActiveRecord::Tokenizer.tokenize(svs).map(&:term)
    assert_equal 2, ActiveSearchActiveRecord::Tokenizer.field_length(svs)

    kana_vs = "あ\uFE00い"
    assert_equal [ "あ", "い", "あい" ], ActiveSearchActiveRecord::Tokenizer.tokenize(kana_vs).map(&:term)
    assert_equal 2, ActiveSearchActiveRecord::Tokenizer.field_length(kana_vs)

    # QueryParser prefix detection ignores trailing standalone marks.
    parser = ActiveSearchActiveRecord::QueryParser.new
    refute parser.parse("foo!\u0301*").first.prefix
    assert parser.parse("x\u0301*").first.prefix
    assert parser.parse("葛\u{E0100}*").first.prefix
  end

  test "query parser splits on Unicode whitespace consistently with tokenizer" do
    parser = ActiveSearchActiveRecord::QueryParser.new

    [ "\u3000", "\u00A0", "\u2003" ].each do |space|
      clauses = parser.parse("全文#{space}検索")
      assert_equal 2, clauses.length, "expected 2 clauses for #{space.inspect}"
      assert_equal [ [ "全文" ], [ "検索" ] ], clauses.map(&:terms)

      prefix_clauses = parser.parse("prog*#{space}python")
      assert_equal 2, prefix_clauses.length, "expected 2 prefix clauses for #{space.inspect}"
      assert prefix_clauses.first.prefix
      assert_equal [ "prog" ], prefix_clauses.first.terms
      refute prefix_clauses.last.prefix
      assert_equal [ "python" ], prefix_clauses.last.terms

      trailing_prefix = parser.parse("prog*#{space}")
      assert_equal 1, trailing_prefix.length
      assert trailing_prefix.first.prefix
      assert_equal [ "prog" ], trailing_prefix.first.terms

      phrase = parser.parse("\"全文#{space}検索\"")
      assert_equal 1, phrase.length
      assert phrase.first.phrase
      assert_equal %w[全文 検索], phrase.first.terms
      assert_equal [ 0, 2 ], phrase.first.positions

      between_quotes = parser.parse("\"alpha beta\"#{space}\"gamma delta\"")
      assert_equal 2, between_quotes.length
      assert between_quotes.all?(&:phrase)
      assert_equal [ %w[alpha beta], %w[gamma delta] ], between_quotes.map(&:terms)

      assert_empty parser.parse(space)
    end
  end
end
