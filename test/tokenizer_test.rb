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
end
