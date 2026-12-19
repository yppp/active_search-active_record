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

  test "field length counts words plus CJK characters" do
    assert_equal 5, ActiveSearchActiveRecord::Tokenizer.field_length("Ruby 全文検索")
  end
end
