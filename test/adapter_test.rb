require "test_helper"

class AdapterTest < ActiveSearchActiveRecordTest
  def setup
    super
    @index = define_index(:articles) do
      text :title
      text :content
      integer :account_id
      string :status
      float :price
      boolean :featured
      date :published_on
      datetime :published_at
      integer :tag_ids, multiple: true
      string :labels, multiple: true
      datetime :seen_at, multiple: true
    end
    @adapter = ActiveSearchActiveRecord::Adapter.new
  end

  def index_document(id, data)
    @adapter.add(@index, document(id: id, data: data, definition: @index.definition))
  end

  def search(query = nil, **options)
    @adapter.search(@index, ActiveSearch::QueryContext.new(query: query, **options))
  end

  test "writes and searches English" do
    index_document("1", title: "Ruby Programming", content: "Learn Ruby")
    response = search("Ruby")
    assert_equal 1, response[:total]
    assert_equal "1", response[:results].first[:id]
  end

  test "searches a Japanese substring through bigrams" do
    index_document("1", title: "全文検索インデックス", content: "検索")
    assert_equal 1, search("検索")[:total]
  end

  test "a Japanese run requires every bigram" do
    index_document("1", title: "全文検索", content: "説明")
    index_document("2", title: "全文", content: "説明")
    index_document("3", title: "全文と検索", content: "説明")
    response = search("全文検索")
    assert_equal 1, response[:total]
    assert_equal [ "1" ], response[:results].map { |row| row[:id] }
  end

  test "a punctuation-split chunk requires every term" do
    index_document("1", title: "ruby/rails", content: "guide")
    index_document("2", title: "ruby", content: "guide")
    index_document("3", title: "rails", content: "guide")
    response = search("ruby/rails")
    assert_equal 1, response[:total]
    assert_equal [ "1" ], response[:results].map { |row| row[:id] }
  end

  test "operator OR applies between clauses while keeping multi-term chunks AND" do
    index_document("1", title: "全文検索", content: "説明")
    index_document("2", title: "全文", content: "説明")
    index_document("3", title: "python", content: "guide")

    or_response = search("全文検索 python", operator: :or)
    assert_equal %w[1 3], or_response[:results].map { |row| row[:id] }.sort

    single_chunk_or = search("全文検索", operator: :or)
    assert_equal [ "1" ], single_chunk_or[:results].map { |row| row[:id] }
  end

  test "Unicode whitespace separates clauses for OR, prefix, phrase, and blank queries (V1)" do
    index_document("1", title: "全文", content: "ruby")
    index_document("2", title: "検索", content: "python")
    index_document("3", title: "programming", content: "python")
    index_document("4", title: "全文 検索", content: "guide")

    [ "\u3000", "\u00A0", "\u2003" ].each do |space|
      or_response = search("全文#{space}検索", operator: :or)
      assert_equal %w[1 2 4], or_response[:results].map { |row| row[:id] }.sort,
        "expected OR matches with #{space.inspect}"

      prefix_response = search("prog*#{space}python")
      assert_equal [ "3" ], prefix_response[:results].map { |row| row[:id] },
        "expected prefix match with #{space.inspect}"

      phrase_response = search("\"全文#{space}検索\"")
      assert_equal [ "4" ], phrase_response[:results].map { |row| row[:id] },
        "expected phrase match with #{space.inspect}"

      blank_response = search(space)
      assert_equal 4, blank_response[:total],
        "expected filter-only scan for whitespace query #{space.inspect}"
    end
  end

  test "searches a single kanji" do
    index_document("1", title: "全文検索", content: "検索")
    assert_equal 1, search("検")[:total]
  end

  test "keeps diacritic and kana variants as distinct terms" do
    index_document("1", title: "か", content: "café")
    index_document("2", title: "が", content: "cafe")
    assert_equal [ "1" ], search("か")[:results].map { |row| row[:id] }
    assert_equal [ "2" ], search("が")[:results].map { |row| row[:id] }
    assert_equal [ "1" ], search("café")[:results].map { |row| row[:id] }
    assert_equal [ "2" ], search("cafe")[:results].map { |row| row[:id] }
  end

  test "no match returns empty results" do
    index_document("1", title: "Ruby", content: "Programming")
    assert_equal 0, search("Python")[:total]
  end

  test "non-empty queries that produce zero tokens return zero matches" do
    index_document("1", title: "Ruby", content: "Programming")
    index_document("2", title: "Python", content: "Guide")

    [ "???", '""', "*", "+++", "!!!" ].each do |query|
      response = search(query)
      assert_equal 0, response[:total], "expected 0 matches for #{query.inspect}"
      assert_equal [], response[:results]
    end

    assert_equal 2, search(nil)[:total]
    assert_equal 2, search("")[:total]
    assert_equal 2, search("   ")[:total]
  end

  test "non-Latin non-CJK scripts search and highlight accurately" do
    index_document("1", title: "Unicode", content: "Привет мир Ελλάδα مرحبا שלום हिन्दी สวัสดี")
    index_document("2", title: "Distractor", content: "Приветствие мирный other text")
    opts = ActiveSearch::Highlighting::Options.new(true)

    {
      "Привет" => "<mark>Привет</mark> мир",
      "Ελλάδα" => "<mark>Ελλάδα</mark>",
      "مرحبا" => "<mark>مرحبا</mark>",
      "שלום" => "<mark>שלום</mark>",
      "हिन्दी" => "<mark>हिन्दी</mark>",
      "สวัสดี" => "<mark>สวัสดี</mark>"
    }.each do |term, expected_snippet|
      response = search(term, highlight_opts: opts)
      assert_equal [ "1" ], response[:results].map { |row| row[:id] }, "expected only doc 1 for #{term}"
      assert_includes response[:results].first[:highlights][:content], expected_snippet
    end
  end

  test "restricts search fields" do
    index_document("1", title: "Ruby", content: "Programming")
    assert_equal 0, search("Programming", fields: [ :title ])[:total]
    assert_equal 1, search("Programming", fields: [ :content ])[:total]
  end

  test "AND requires all query words and OR requires one" do
    index_document("1", title: "Ruby", content: "Programming")
    index_document("2", title: "Ruby", content: "Rails")
    assert_equal 1, search("Ruby Programming", operator: :and)[:total]
    assert_equal 2, search("Ruby Programming", operator: :or)[:total]
  end

  test "quoted phrase only matches consecutive tokens" do
    index_document("1", title: "Ruby Programming", content: "Guide")
    index_document("2", title: "Programming Ruby", content: "Guide")
    assert_equal 1, search('"Ruby Programming"')[:total]
  end

  test "prefix matches Latin terms" do
    index_document("1", title: "Programming", content: "Guide")
    assert_equal 1, search("prog*")[:total]
  end

  test "update replaces terms and does not leak document frequency" do
    index_document("1", title: "Ruby", content: "Old")
    index_document("1", title: "Python", content: "New")
    assert_equal 0, search("Ruby")[:total]
    assert_equal 0, ActiveSearchActiveRecord::Models::Term.find_by(term: "ruby").document_frequency
  end

  test "delete removes document and frequencies" do
    index_document("1", title: "Ruby", content: "Old")
    @adapter.remove(@index, "1")
    assert_equal 0, search("Ruby")[:total]
    assert_equal 0, ActiveSearchActiveRecord::Models::Term.find_by(term: "ruby").document_frequency
  end

  test "scalar datetime equality filters match scalar and multiple fields" do
    t1 = Time.utc(2026, 3, 1, 12, 0, 0, 123_456)
    t2 = Time.utc(2026, 4, 1, 12, 0, 0)
    index_document("1", title: "Doc 1", published_at: t1, seen_at: [ t1, t2 ])
    index_document("2", title: "Doc 2", published_at: t2, seen_at: t2)

    by_scalar = search(nil, conditions: ActiveSearch::Conditions.new([
      ActiveSearch::Conditions::Condition.new(field: :published_at, value: t1)
    ]))
    assert_equal [ "1" ], by_scalar[:results].map { |row| row[:id] }

    by_multiple_array = search(nil, conditions: ActiveSearch::Conditions.new([
      ActiveSearch::Conditions::Condition.new(field: :seen_at, value: t1)
    ]))
    assert_equal [ "1" ], by_multiple_array[:results].map { |row| row[:id] }

    by_multiple_scalar_write = search(nil, conditions: ActiveSearch::Conditions.new([
      ActiveSearch::Conditions::Condition.new(field: :seen_at, value: t2)
    ]))
    assert_equal %w[1 2], by_multiple_scalar_write[:results].map { |row| row[:id] }.sort
  end

  test "float equality, range, and sort preserve double precision (S1)" do
    index_document("f1", title: "small", price: 0.1)
    index_document("f2", title: "price", price: 19.99)
    index_document("f3", title: "large", price: 123_456.78)

    [ [ "f1", 0.1 ], [ "f2", 19.99 ], [ "f3", 123_456.78 ] ].each do |expected_id, value|
      eq_res = search(nil, conditions: ActiveSearch::Conditions.new([
        ActiveSearch::Conditions::Condition.new(field: :price, value: value)
      ]))
      assert_equal [ expected_id ], eq_res[:results].map { |row| row[:id] }, "expected exact match for #{value}"
      assert_equal value, eq_res[:results].first[:fields][:price]
    end

    ge_res = search(nil, conditions: ActiveSearch::Conditions.new([
      ActiveSearch::Conditions::Condition.new(field: :price, value: 19.99..)
    ]), sort: [ { price: :asc } ])
    assert_equal %w[f2 f3], ge_res[:results].map { |row| row[:id] }

    le_res = search(nil, conditions: ActiveSearch::Conditions.new([
      ActiveSearch::Conditions::Condition.new(field: :price, value: ..0.1)
    ]))
    assert_equal [ "f1" ], le_res[:results].map { |row| row[:id] }
  end

  test "case-distinct document_id values do not collide (S2)" do
    index_document("abc", title: "lower doc", price: 1.0)
    index_document("ABC", title: "upper doc", price: 2.0)

    all_ids = search(nil)[:results].map { |row| row[:id] }.sort
    assert_equal %w[ABC abc], all_ids
    assert_equal [ "abc" ], search("lower")[:results].map { |row| row[:id] }
    assert_equal [ "ABC" ], search("upper")[:results].map { |row| row[:id] }

    index_document("ABC", title: "upper updated", price: 3.0)
    assert_equal [ "abc" ], search("lower")[:results].map { |row| row[:id] }
    assert_equal [ "ABC" ], search("updated")[:results].map { |row| row[:id] }

    @adapter.remove(@index, "ABC")
    assert_equal [ "abc" ], search(nil)[:results].map { |row| row[:id] }
  end

  test "sub-microsecond datetime equality and range filters truncate consistently with storage (V3)" do
    t_nano = Time.utc(2026, 3, 1, 12, 0, 0, Rational(123_456_789, 1000))
    t_high_nano = Time.utc(2026, 3, 1, 12, 0, 0, Rational(123_456_999, 1000))
    t_trunc = Time.utc(2026, 3, 1, 12, 0, 0, 123_456)
    t_prev_usec = Time.utc(2026, 3, 1, 12, 0, 0, 123_455)
    t_next_usec = Time.utc(2026, 3, 1, 12, 0, 0, 123_457)
    t_pre_epoch = Time.utc(1969, 12, 31, 23, 59, 59, Rational(123_456_789, 1000))

    index_document("dt1", title: "nano", published_at: t_nano, seen_at: [ t_nano ])
    index_document("dt2", title: "high", published_at: t_high_nano)
    index_document("dt3", title: "trunc", published_at: t_trunc)
    index_document("dt4", title: "next", published_at: t_next_usec)
    index_document("dt5", title: "pre_epoch", published_at: t_pre_epoch)

    eq_nano = search(nil, conditions: ActiveSearch::Conditions.new([
      ActiveSearch::Conditions::Condition.new(field: :published_at, value: t_nano)
    ]))
    assert_equal %w[dt1 dt2 dt3], eq_nano[:results].map { |row| row[:id] }.sort

    eq_multi = search(nil, conditions: ActiveSearch::Conditions.new([
      ActiveSearch::Conditions::Condition.new(field: :seen_at, value: t_nano)
    ]))
    assert_equal [ "dt1" ], eq_multi[:results].map { |row| row[:id] }

    eq_pre_epoch = search(nil, conditions: ActiveSearch::Conditions.new([
      ActiveSearch::Conditions::Condition.new(field: :published_at, value: t_pre_epoch)
    ]))
    assert_equal [ "dt5" ], eq_pre_epoch[:results].map { |row| row[:id] }

    # Non-UTC offset and DateTime compare accurately at microsecond precision.
    t_offset = t_nano.getlocal("+09:00")
    eq_offset = search(nil, conditions: ActiveSearch::Conditions.new([
      ActiveSearch::Conditions::Condition.new(field: :published_at, value: t_offset)
    ]))
    assert_equal %w[dt1 dt2 dt3], eq_offset[:results].map { |row| row[:id] }.sort

    # Inclusive and exclusive range boundaries match truncated storage precision.
    ge_nano = search(nil, conditions: ActiveSearch::Conditions.new([
      ActiveSearch::Conditions::Condition.new(field: :published_at, value: t_nano..)
    ]))
    assert_equal %w[dt1 dt2 dt3 dt4], ge_nano[:results].map { |row| row[:id] }.sort

    le_nano = search(nil, conditions: ActiveSearch::Conditions.new([
      ActiveSearch::Conditions::Condition.new(field: :published_at, value: ..t_nano)
    ]))
    assert_equal %w[dt1 dt2 dt3 dt5], le_nano[:results].map { |row| row[:id] }.sort

    lt_nano = search(nil, conditions: ActiveSearch::Conditions.new([
      ActiveSearch::Conditions::Condition.new(field: :published_at, value: ...t_nano)
    ]))
    assert_equal [ "dt5" ], lt_nano[:results].map { |row| row[:id] }

    between = search(nil, conditions: ActiveSearch::Conditions.new([
      ActiveSearch::Conditions::Condition.new(field: :published_at, value: t_prev_usec...t_next_usec)
    ]))
    assert_equal %w[dt1 dt2 dt3], between[:results].map { |row| row[:id] }.sort
  end

  test "missing-value filter and reject treat boolean false as present" do
    index_document("1", title: "True doc", featured: true)
    index_document("2", title: "False doc", featured: false)
    index_document("3", title: "Missing doc")

    missing = search(nil, conditions: ActiveSearch::Conditions.new([
      ActiveSearch::Conditions::Condition.new(field: :featured, value: nil, include_missing: true)
    ]))
    assert_equal [ "3" ], missing[:results].map { |row| row[:id] }

    not_missing = search(nil, conditions: ActiveSearch::Conditions.new([
      ActiveSearch::Conditions::Condition.new(field: :featured, value: nil, include_missing: true, negated: true)
    ]))
    assert_equal %w[1 2], not_missing[:results].map { |row| row[:id] }.sort

    true_or_missing = search(nil, conditions: ActiveSearch::Conditions.new([
      ActiveSearch::Conditions::Condition.new(field: :featured, value: [ true, nil ], include_missing: true)
    ]))
    assert_equal %w[1 3], true_or_missing[:results].map { |row| row[:id] }.sort
  end

  test "filters support equality IN ranges missing and reject" do
    index_document("1", title: "Ruby", account_id: 2, status: "published")
    index_document("2", title: "Ruby", account_id: 5, status: "draft")
    index_document("3", title: "Ruby", account_id: 9)
    assert_equal 1, search("Ruby", conditions: ActiveSearch::Conditions.new([
      ActiveSearch::Conditions::Condition.new(field: :account_id, value: 2)
    ]))[:total]
    assert_equal 2, search("Ruby", conditions: ActiveSearch::Conditions.new([
      ActiveSearch::Conditions::Condition.new(field: :account_id, value: [ 2, 5 ])
    ]))[:total]
    assert_equal 2, search("Ruby", conditions: ActiveSearch::Conditions.new([
      ActiveSearch::Conditions::Condition.new(field: :account_id, value: 5..)
    ]))[:total]
    assert_equal 1, search("Ruby", conditions: ActiveSearch::Conditions.new([
      ActiveSearch::Conditions::Condition.new(field: :status, value: [], include_missing: true)
    ]))[:total]
    assert_equal 2, search("Ruby", conditions: ActiveSearch::Conditions.new([
      ActiveSearch::Conditions::Condition.new(field: :status, value: "draft", negated: true)
    ]))[:total]
  end

  test "multiple fields match any element" do
    index_document("1", title: "Ruby", tag_ids: [ 2, 4 ])
    assert_equal 1, search("Ruby", conditions: ActiveSearch::Conditions.new([
      ActiveSearch::Conditions::Condition.new(field: :tag_ids, value: 4)
    ]))[:total]
  end

  test "text fields accept Array of String with position gaps so phrases do not span elements" do
    opts = ActiveSearch::Highlighting::Options.new(true)
    # Bypass ActiveSearch::Document#cast_data! (rails-active_search 0.1.0 restricts multiple: true
    # to integer/string/datetime and validates scalar text fields) to exercise adapter-level F6 support.
    raw_doc = Struct.new(:id, :data, :definition, :search_fields) do
      def narrow_to(_definition) = self
    end
    @adapter.add(@index, raw_doc.new("1", { title: "doc1", content: [ "ruby programming", "rails guide" ] }, @index.definition, @index.definition.search_fields))
    @adapter.add(@index, raw_doc.new("2", { title: "doc2", content: [ "ruby", "ruby rails" ] }, @index.definition, @index.definition.search_fields))
    @adapter.add(@index, raw_doc.new("3", { title: "doc3", content: [ "全文", "検索" ] }, @index.definition, @index.definition.search_fields))

    assert_equal %w[1 2], search("ruby", fields: [ :content ])[:results].map { |row| row[:id] }.sort
    assert_equal [ "1" ], search('"ruby programming"', fields: [ :content ])[:results].map { |row| row[:id] }
    assert_equal [ "2" ], search('"ruby rails"', fields: [ :content ])[:results].map { |row| row[:id] }
    assert_equal 0, search('"programming rails"', fields: [ :content ])[:total]
    assert_equal 0, search('"全文 検索"', fields: [ :content ])[:total]
    assert_equal [ "3" ], search("全文 検索", fields: [ :content ])[:results].map { |row| row[:id] }

    # Phrase highlighting respects element boundaries and position gaps.
    hl_doc2 = search('"ruby rails"', fields: [ :content ], highlight_opts: opts)[:results].first[:highlights]
    assert_equal "ruby <mark>ruby</mark> <mark>rails</mark>", hl_doc2[:content]

    # Length counts real tokens, not virtual gaps.
    doc1 = ActiveSearchActiveRecord::Models::Document.find_by!(document_id: "1")
    assert_equal 4, JSON.parse(doc1.field_lengths_json)["content"]
  end

  test "nil elements inside multiple fields are dropped rather than coerced or raising" do
    # Bypass ActiveSearch::Document#cast_data! (rails-active_search 0.1.0 rejects nil elements
    # inside multiple arrays) to exercise adapter-level F7 defenses directly.
    raw_doc = Struct.new(:id, :data, :definition, :search_fields) do
      def narrow_to(_definition) = self
    end
    @adapter.add(@index, raw_doc.new(
      "1",
      { title: "nils", labels: [ "a", nil ], tag_ids: [ 1, nil ], seen_at: [ nil ] },
      @index.definition,
      @index.definition.search_fields
    ))
    doc = ActiveSearchActiveRecord::Models::Document.find_by!(document_id: "1")
    rows = ActiveSearchActiveRecord::Models::FieldValue.where(document_row_id: doc.id)

    assert_equal [ "a" ], rows.where(field: "labels").pluck(:string_value)
    assert_equal [ 1 ], rows.where(field: "tag_ids").pluck(:integer_value)
    assert_equal [ ActiveSearchActiveRecord::Adapter::EMPTY_COLLECTION_VALUE_TYPE ],
      rows.where(field: "seen_at").pluck(:value_type)

    # Filtering for missing seen_at excludes [nil] (compacted to present empty collection).
    missing_seen = search(nil, conditions: ActiveSearch::Conditions.new([
      ActiveSearch::Conditions::Condition.new(field: :seen_at, value: nil, include_missing: true)
    ]))
    assert_equal [], missing_seen[:results].map { |row| row[:id] }

    # Labels with nil do not spuriously match "".
    empty_string_labels = search(nil, conditions: ActiveSearch::Conditions.new([
      ActiveSearch::Conditions::Condition.new(field: :labels, value: "")
    ]))
    assert_equal [], empty_string_labels[:results].map { |row| row[:id] }

    # Also verify boolean/date multiple field definitions directly via field_values_for.
    fake_field = Struct.new(:name, :type, :multiple?)
    fake_def = Struct.new(:fields).new([
      fake_field.new(:flags, :boolean, true),
      fake_field.new(:dates, :date, true)
    ])
    fake_doc = Struct.new(:definition, :data).new(fake_def, { flags: [ true, nil ], dates: [ nil ] })
    generated = @adapter.send(:field_values_for, 99, fake_doc)
    flags_rows = generated.select { |r| r[:field] == "flags" }
    dates_rows = generated.select { |r| r[:field] == "dates" }
    assert_equal [ true ], flags_rows.map { |r| r[:boolean_value] }
    assert_equal [ ActiveSearchActiveRecord::Adapter::EMPTY_COLLECTION_VALUE_TYPE ], dates_rows.map { |r| r[:value_type] }
  end

  test "empty collections on multiple fields are treated as present rather than missing" do
    index_document("1", title: "Populated", tag_ids: [ 1, 50 ], labels: [ "urgent" ])
    index_document("2", title: "Empty", tag_ids: [], labels: [])
    index_document("3", title: "Missing")

    missing_tags = search(nil, conditions: ActiveSearch::Conditions.new([
      ActiveSearch::Conditions::Condition.new(field: :tag_ids, value: nil, include_missing: true)
    ]))
    assert_equal [ "3" ], missing_tags[:results].map { |row| row[:id] }

    present_tags = search(nil, conditions: ActiveSearch::Conditions.new([
      ActiveSearch::Conditions::Condition.new(field: :tag_ids, value: nil, include_missing: true, negated: true)
    ]))
    assert_equal %w[1 2], present_tags[:results].map { |row| row[:id] }.sort

    fifty_or_missing = search(nil, conditions: ActiveSearch::Conditions.new([
      ActiveSearch::Conditions::Condition.new(field: :tag_ids, value: [ 50, nil ], include_missing: true)
    ]))
    assert_equal %w[1 3], fifty_or_missing[:results].map { |row| row[:id] }.sort

    eq_fifty = search(nil, conditions: ActiveSearch::Conditions.new([
      ActiveSearch::Conditions::Condition.new(field: :tag_ids, value: 50)
    ]))
    assert_equal [ "1" ], eq_fifty[:results].map { |row| row[:id] }

    range_match = search(nil, conditions: ActiveSearch::Conditions.new([
      ActiveSearch::Conditions::Condition.new(field: :tag_ids, value: 40..60)
    ]))
    assert_equal [ "1" ], range_match[:results].map { |row| row[:id] }

    missing_labels = search(nil, conditions: ActiveSearch::Conditions.new([
      ActiveSearch::Conditions::Condition.new(field: :labels, value: nil, include_missing: true)
    ]))
    assert_equal [ "3" ], missing_labels[:results].map { |row| row[:id] }

    present_labels = search(nil, conditions: ActiveSearch::Conditions.new([
      ActiveSearch::Conditions::Condition.new(field: :labels, value: nil, include_missing: true, negated: true)
    ]))
    assert_equal %w[1 2], present_labels[:results].map { |row| row[:id] }.sort

    empty_doc = search(nil)[:results].find { |row| row[:id] == "2" }
    assert empty_doc[:fields].key?(:tag_ids)
    assert_equal [], empty_doc[:fields][:tag_ids]
    assert empty_doc[:fields].key?(:labels)
    assert_equal [], empty_doc[:fields][:labels]

    # Replacing empty collection with absent clears the presence marker.
    index_document("2", title: "Now missing")
    missing_after_replace = search(nil, conditions: ActiveSearch::Conditions.new([
      ActiveSearch::Conditions::Condition.new(field: :tag_ids, value: nil, include_missing: true)
    ]))
    assert_equal %w[2 3], missing_after_replace[:results].map { |row| row[:id] }.sort
  end

  test "filter any groups alternatives" do
    index_document("1", title: "Ruby", account_id: 2, status: "draft")
    index_document("2", title: "Ruby", account_id: 5, status: "published")
    group = ActiveSearch::Conditions::Group.new(branches: [
      ActiveSearch::Conditions.new([ ActiveSearch::Conditions::Condition.new(field: :account_id, value: 2) ]),
      ActiveSearch::Conditions.new([ ActiveSearch::Conditions::Condition.new(field: :status, value: "published") ])
    ])
    assert_equal 2, search("Ruby", conditions: ActiveSearch::Conditions.new([ group ]))[:total]
  end

  test "sorts and paginates with exact total" do
    5.times { |i| index_document(i.to_s, title: "Ruby", account_id: 5 - i) }
    response = search("Ruby", sort: [ { account_id: :asc } ], limit: 2, offset: 1)
    assert_equal 5, response[:total]
    assert_equal 2, response[:results].length
    assert_equal 0, search("Ruby", limit: 0)[:results].length
    assert_equal 5, search("Ruby", limit: 0)[:total]
    assert_equal 0, search("Ruby", limit: -1)[:results].length
    assert_equal 5, search("Ruby", offset: -3)[:results].length
    assert_equal 5, search("Ruby", limit: nil)[:results].length
    assert_equal 3, search("Ruby", limit: nil, offset: 2)[:results].length
    assert_equal 5, search("Ruby", limit: nil, offset: nil)[:results].length
  end

  test "returns typed fields" do
    time = Time.utc(2024, 1, 2, 3, 4, 5, 123_456)
    index_document("1", title: "Ruby", account_id: 2, price: 1.5, featured: true,
      published_on: Date.new(2024, 1, 2), published_at: time, tag_ids: [ 1, 2 ], labels: [ "a" ])
    fields = search("Ruby")[:results].first[:fields]
    assert_equal 2, fields[:account_id]
    assert_equal 1.5, fields[:price]
    assert_equal true, fields[:featured]
    assert_equal [ 1, 2 ], fields[:tag_ids]
  end

  test "highlights English Japanese and HTML" do
    index_document("1", title: "<script>x</script> <mark>fake</mark> Ruby", content: "全文検索")
    highlights = search("Ruby", highlight_opts: ActiveSearch::Highlighting::Options.new(true))[:results].first[:highlights]
    refute_includes highlights[:title], "<script>"
    assert_includes highlights[:title], "&lt;script&gt;x&lt;/script&gt;"
    assert_includes highlights[:title], "&lt;mark&gt;fake&lt;/mark&gt;"
    assert_includes highlights[:title], "<mark>Ruby</mark>"
    assert highlights[:title].html_safe?
    refute_includes highlights, :content

    japanese_highlights = search("検索", highlight_opts: ActiveSearch::Highlighting::Options.new(true))[:results].first[:highlights]
    assert_includes japanese_highlights[:content], "<mark>検索</mark>"
  end

  test "write inside a rolled back transaction leaves no rows" do
    ActiveRecord::Base.transaction do
      index_document("1", title: "Ruby")
      raise ActiveRecord::Rollback
    end
    assert_equal 0, ActiveSearchActiveRecord::Models::Document.count
    assert_equal 0, ActiveSearchActiveRecord::Models::Posting.count
  end

  test "committed write is searchable" do
    ActiveRecord::Base.transaction { index_document("1", title: "Ruby") }
    assert_equal 1, search("Ruby")[:total]
  end

  test "missing tables raise a documented error" do
    ActiveRecord::Base.connection.drop_table :active_search_ar_documents
    error = assert_raises(ActiveRecord::StatementInvalid) { @adapter.observe_index(@index) }
    assert_match(/active_search_ar_documents/, error.message)
    assert_match(/rails generate active_search_active_record:install/, error.message)
  ensure
    text_options = ActiveRecord::Base.connection.adapter_name.match?(/mysql/i) ? { limit: 16_777_215 } : {}
    ActiveRecord::Base.connection.create_table :active_search_ar_documents do |t|
      t.string :index_name, null: false
      t.string :document_id, null: false
      t.text :fields_json, **text_options
      t.text :field_lengths_json, **text_options
      t.timestamps
    end
    ActiveRecord::Base.connection.add_index :active_search_ar_documents, [ :index_name, :document_id ], unique: true
  end

  test "sort_by_relevance works alone and combined with a field sort" do
    score_sentinel = ActiveSearch.const_get(:Score, false)
    index_document("1", title: "Ruby", content: "Guide", account_id: 2)
    index_document("2", title: "Ruby Ruby Ruby", content: "Guide", account_id: 1)
    index_document("3", title: "Ruby Ruby Ruby", content: "Guide", account_id: 5)

    relevance_only = search("Ruby", sort: [ score_sentinel ])
    assert_equal 3, relevance_only[:total]
    assert_equal "1", relevance_only[:results].last[:id]
    assert_operator relevance_only[:results].first[:score], :>, relevance_only[:results].last[:score]

    combined = search("Ruby", sort: [ score_sentinel, { account_id: :desc } ])
    assert_equal %w[3 2 1], combined[:results].map { |row| row[:id] }

    field_then_relevance = search("Ruby", sort: [ { account_id: :asc }, score_sentinel ])
    assert_equal %w[2 1 3], field_then_relevance[:results].map { |row| row[:id] }
  end

  test "score_sort? only matches the ActiveSearch::Score sentinel module" do
    score_sentinel = ActiveSearch.const_get(:Score, false)
    assert @adapter.send(:score_sort?, score_sentinel)
    refute @adapter.send(:score_sort?, :Score)
    refute @adapter.send(:score_sort?, "Score")
    refute @adapter.send(:score_sort?, :score)
    refute @adapter.send(:score_sort?, "score")
  end

  test "multi-word CJK and mixed CJK+Latin quoted phrases preserve token positions" do
    index_document("1", title: "全文 検索", content: "説明")
    index_document("2", title: "全文と検索", content: "説明")
    index_document("3", title: "全文検索 ruby rails", content: "説明")
    index_document("4", title: "全文検索 foo ruby", content: "説明")

    # "全文検索" also emits 全文@0 and 検索@2 because spaces do not advance token positions,
    # whereas "全文と検索" has 全文@0 and 検索@3 and must not match.
    space_phrase = search('"全文 検索"')
    assert_equal %w[1 3 4], space_phrase[:results].map { |row| row[:id] }.sort

    mixed_phrase = search('"全文検索 ruby"')
    assert_equal [ "3" ], mixed_phrase[:results].map { |row| row[:id] }

    empty_quote_and_term = search('ruby ""')
    assert_equal %w[3 4], empty_quote_and_term[:results].map { |row| row[:id] }.sort
  end

  test "prefix queries escape LIKE wildcards and normalize NFKC" do
    index_document("1", title: "Ruby Programming", content: "foo_bar")
    index_document("2", title: "Python Guide", content: "fooxbar")

    assert_equal 0, search("%*")[:total]
    assert_equal 0, search("_*")[:total]
    assert_equal 0, search("\\*")[:total]
    assert_equal [ "1" ], search("foo_bar*")[:results].map { |row| row[:id] }
    assert_equal [ "1" ], search("foo_b*")[:results].map { |row| row[:id] }
    assert_equal [], search("foo_*")[:results].map { |row| row[:id] }
    assert_equal [ "1" ], search("ＲＵＢ*")[:results].map { |row| row[:id] }

    # Ensure highlighting also escapes LIKE wildcards in prefix terms.
    hl = search("%*", highlight_opts: ActiveSearch::Highlighting::Options.new(true))
    assert_equal 0, hl[:total]
  end

  test "prefix queries handle repeated trailing stars, symbols, and multi-character CJK" do
    index_document("1", title: "ruby/programming", content: "全文検索エンジン")
    index_document("2", title: "ruby", content: "全文と検索")
    index_document("3", title: "python", content: "全文")
    index_document("4", title: "programming", content: "guide")

    assert_equal %w[1 4], search("prog**")[:results].map { |row| row[:id] }.sort
    assert_equal %w[1 4], search("(prog*")[:results].map { |row| row[:id] }.sort
    assert_equal [ "1" ], search("ruby/prog*")[:results].map { |row| row[:id] }
    assert_equal %w[1 3], search("ruby/prog* python", operator: :or)[:results].map { |row| row[:id] }.sort
    assert_equal [ "1" ], search("全文検索*")[:results].map { |row| row[:id] }
    assert_equal %w[1 2 3], search("全*")[:results].map { |row| row[:id] }.sort
  end

  test "snippet true truncates long English and CJK fields using default size" do
    long_english = ("alpha " * 40) + "Ruby" + (" omega" * 40)
    long_cjk = ("あいうえお" * 40) + "検索" + ("かきくけこ" * 40)
    index_document("1", title: "Short", content: long_english)
    index_document("2", title: "短文", content: long_cjk)

    options = ActiveSearch::Highlighting::Options.new(content: { snippet: true })

    english_hl = search("Ruby", highlight_opts: options)[:results].first[:highlights][:content]
    assert_includes english_hl, "<mark>Ruby</mark>"
    assert_includes english_hl, ActiveSearch::Highlighting::SNIPPET_ELLIPSIS
    assert_operator english_hl.length, :<, long_english.length

    cjk_hl = search("検索", highlight_opts: options)[:results].first[:highlights][:content]
    assert_includes cjk_hl, "<mark>検索</mark>"
    assert_includes cjk_hl, ActiveSearch::Highlighting::SNIPPET_ELLIPSIS
    assert_operator cjk_hl.length, :<, long_cjk.length
  end

  test "character snippets do not leave unclosed mark tags when slicing inside a match" do
    index_document("1", title: "t", content: "aaa supercalifragilistic bbb")
    options = ActiveSearch::Highlighting::Options.new(content: { snippet: { characters: 10 } })

    fragment = search("supercalifragilistic", highlight_opts: options)[:results].first[:highlights][:content]
    assert fragment.html_safe?
    assert_equal 1, fragment.scan("<mark>").length
    assert_equal 1, fragment.scan("</mark>").length
    assert_includes fragment, "<mark>superc</mark>"
    assert_includes fragment, ActiveSearch::Highlighting::SNIPPET_ELLIPSIS
  end

  test "highlighting strips forged markers, normalizes NFKC, merges overlaps, and respects word boundaries" do
    index_document("1", title: "he likes the weather", content: "\uE000forged\uE001 ＲＵＢＹ 全文検索")
    opts = ActiveSearch::Highlighting::Options.new(true)

    he_hl = search("he", highlight_opts: opts)[:results].first[:highlights][:title]
    assert_equal "<mark>he</mark> likes the weather", he_hl

    ruby_hl = search("ruby", highlight_opts: opts)[:results].first[:highlights][:content]
    refute_includes ruby_hl, "<mark>forged</mark>"
    assert_includes ruby_hl, "forged"
    assert_includes ruby_hl, "<mark>ＲＵＢＹ</mark>"

    cjk_hl = search("全文検索", highlight_opts: opts)[:results].first[:highlights][:content]
    assert_includes cjk_hl, "<mark>全文検索</mark>"
    assert_equal 1, cjk_hl.scan("<mark>").length
    assert_equal 1, cjk_hl.scan("</mark>").length
  end

  test "highlighting keeps embedded markers as token separators without shifting positions (V-2)" do
    opts = ActiveSearch::Highlighting::Options.new(true)
    # Bypass ActiveSearch::Document marker stripping (rails-active_search 0.1.0 strips
    # U+E000/U+E001 on ingestion) to verify mark_matches stays aligned with Tokenizer.tokenize
    # if stored text ever contains embedded markers.
    raw_doc = Struct.new(:id, :data, :definition, :search_fields) do
      def narrow_to(_definition) = self
    end
    @adapter.add(@index, raw_doc.new(
      "1",
      { title: "foo\uE000bar\uE001 baz", content: "日\uE000本 語" },
      @index.definition,
      @index.definition.search_fields
    ))

    foo_hl = search("foo", highlight_opts: opts)[:results].first[:highlights][:title]
    assert_equal "<mark>foo</mark>bar baz", foo_hl

    bar_hl = search("bar", highlight_opts: opts)[:results].first[:highlights][:title]
    assert_equal "foo<mark>bar</mark> baz", bar_hl

    phrase_hl = search('"bar baz"', highlight_opts: opts)[:results].first[:highlights][:title]
    assert_equal "foo<mark>bar</mark> <mark>baz</mark>", phrase_hl

    assert_equal 0, search("foobar", highlight_opts: opts)[:total]
    assert_equal 0, search("日本", highlight_opts: opts)[:total]

    cjk_hl = search("日", highlight_opts: opts)[:results].first[:highlights][:content]
    assert_equal "<mark>日</mark>本 語", cjk_hl
  end

  test "highlighting matches NFD accented Latin and decomposed kana" do
    opts = ActiveSearch::Highlighting::Options.new(true)
    index_document("1", title: "cafe\u0301", content: "か\u3099い は\u309Aん ｶ\uFF9E")

    latin = search("café", highlight_opts: opts)[:results]
    assert_equal [ "1" ], latin.map { |row| row[:id] }
    assert_equal "<mark>cafe\u0301</mark>", latin.first[:highlights][:title]

    ga = search("がい", highlight_opts: opts)[:results]
    assert_equal [ "1" ], ga.map { |row| row[:id] }
    assert_includes ga.first[:highlights][:content], "<mark>か\u3099い</mark>"

    pa = search("ぱん", highlight_opts: opts)[:results]
    assert_equal [ "1" ], pa.map { |row| row[:id] }
    assert_includes pa.first[:highlights][:content], "<mark>は\u309Aん</mark>"

    halfwidth = search("ガ", highlight_opts: opts)[:results]
    assert_equal [ "1" ], halfwidth.map { |row| row[:id] }
    assert_includes halfwidth.first[:highlights][:content], "<mark>ｶ\uFF9E</mark>"
  end

  test "highlighting does not over-join U+0E33, U+0EB3, U+FF9E, or U+FF9F onto preceding characters (V2)" do
    opts = ActiveSearch::Highlighting::Options.new(true)
    index_document("1", title: "ruby\uFF9E guide", content: "日本語\uFF9E テスト")
    index_document("2", title: "ruby\uFF9F guide", content: "日本語\u0E33 テスト")
    index_document("3", title: "hello \u0E33 world", content: "日本語\u0EB3 テスト")
    index_document("4", title: "hello \u0EB3 world", content: "alpha beta \u0E33 gamma")
    index_document("5", title: "ﾊ\uFF9F ん か\uFF9E い", content: "guide")

    assert_equal "<mark>ruby</mark>\uFF9E guide",
      search("ruby", highlight_opts: opts)[:results].find { |r| r[:id] == "1" }[:highlights][:title]
    assert_equal "<mark>ruby</mark>\uFF9F guide",
      search("ruby", highlight_opts: opts)[:results].find { |r| r[:id] == "2" }[:highlights][:title]
    assert_equal "<mark>日本語</mark>\uFF9E テスト",
      search("日本語", highlight_opts: opts)[:results].find { |r| r[:id] == "1" }[:highlights][:content]
    assert_equal "<mark>日本語</mark>\u0E33 テスト",
      search("日本語", highlight_opts: opts)[:results].find { |r| r[:id] == "2" }[:highlights][:content]
    assert_equal "日本語<mark>\u0E33</mark> テスト",
      search("\u0E32", highlight_opts: opts)[:results].find { |r| r[:id] == "2" }[:highlights][:content]
    assert_equal "hello <mark>\u0E33</mark> world",
      search("\u0E32", highlight_opts: opts)[:results].find { |r| r[:id] == "3" }[:highlights][:title]
    assert_equal "hello <mark>\u0EB3</mark> world",
      search("\u0EB2", highlight_opts: opts)[:results].find { |r| r[:id] == "4" }[:highlights][:title]
    assert_equal "<mark>日本語</mark>\u0EB3 テスト",
      search("日本語", highlight_opts: opts)[:results].find { |r| r[:id] == "3" }[:highlights][:content]

    # Composable halfwidth/hiragana dakuten and handakuten still merge accurately.
    assert_equal "<mark>ﾊ\uFF9F</mark> ん <mark>か\uFF9E</mark> い",
      search("パ が", highlight_opts: opts)[:results].find { |r| r[:id] == "5" }[:highlights][:title]

    # word_snippet must never emit empty <mark></mark>.
    snippet_opts = ActiveSearch::Highlighting::Options.new(content: { snippet: { words: 1 } })
    snippet = search("\u0E32", highlight_opts: snippet_opts)[:results].find { |r| r[:id] == "4" }[:highlights][:content]
    refute_includes snippet, "<mark></mark>"
    assert_equal "... <mark>\u0E33</mark> ...", snippet

    open_marker = ActiveSearch::Highlighting::STORE_OPEN_MARKER
    close_marker = ActiveSearch::Highlighting::STORE_CLOSE_MARKER
    forced_split = @adapter.send(:word_snippet, "alpha beta#{open_marker} #{close_marker}gamma delta", 1)
    refute_includes forced_split, "#{open_marker}#{close_marker}"
  end

  test "highlighting does not partially mark hyphenated, dotted, or underscored tokens" do
    opts = ActiveSearch::Highlighting::Options.new(true)
    index_document("1", title: "foo-bar foo.bar foo_bar foo", content: "foo-bar")

    hl = search("foo", highlight_opts: opts)[:results].first[:highlights]
    assert_equal "foo-bar foo.bar foo_bar <mark>foo</mark>", hl[:title]
    refute_includes hl, :content

    compound_hl = search("foo-bar", highlight_opts: opts)[:results].first[:highlights]
    assert_equal "<mark>foo-bar</mark> foo.bar foo_bar foo", compound_hl[:title]
  end

  test "word_snippet shifts start back near end of text and ignores leading whitespace" do
    open_marker = ActiveSearch::Highlighting::STORE_OPEN_MARKER
    close_marker = ActiveSearch::Highlighting::STORE_CLOSE_MARKER

    words = (1..19).map { |i| "w#{i}" } + [ "#{open_marker}target#{close_marker}" ]
    snippet = @adapter.send(:word_snippet, words.join(" "), 10)
    visible_words = snippet.delete_prefix("#{ActiveSearch::Highlighting::SNIPPET_ELLIPSIS} ").split
    assert_equal 10, visible_words.length
    assert_equal "w11", visible_words.first
    assert_equal "#{open_marker}target#{close_marker}", visible_words.last

    leading_ws = "   one two three four"
    assert_equal leading_ws, @adapter.send(:word_snippet, leading_ws, 4)

    assert_equal "", @adapter.send(:word_snippet, "hello world", 0)
    assert_equal "", @adapter.send(:word_snippet, "hello world", -2)
    assert_equal "", @adapter.send(:character_snippet, "hello world", 0)
    assert_equal "", @adapter.send(:character_snippet, "hello world", -2)
  end

  test "phrase and OR scoring and highlighting exclude unmatched clauses and solo phrase tokens" do
    opts = ActiveSearch::Highlighting::Options.new(true)

    # Case 1: phrase query must not highlight or score solo tokens in the same or another field.
    index_document("1", title: "ruby programming and solo ruby", content: "only ruby here")
    index_document("2", title: "ruby programming", content: "guide")

    phrase_res = search('"ruby programming"', highlight_opts: opts)[:results]
    doc1 = phrase_res.find { |row| row[:id] == "1" }
    doc2 = phrase_res.find { |row| row[:id] == "2" }

    assert_equal "<mark>ruby</mark> <mark>programming</mark> and solo ruby", doc1[:highlights][:title]
    refute_includes doc1[:highlights], :content

    # Compute expected score for doc1 using ONLY title ruby (tf=1) and title programming (tf=1).
    idf_ruby = Math.log(1 + ((2 - 2 + 0.5) / (2 + 0.5)))
    idf_prog = Math.log(1 + ((2 - 2 + 0.5) / (2 + 0.5)))
    avg_title = (5 + 2) / 2.0
    denom_doc1 = 1.2 * (0.25 + 0.75 * 5 / avg_title)
    expected_doc1_score = (idf_ruby + idf_prog) * ((1 * 2.2) / (1 + denom_doc1))
    assert_in_delta expected_doc1_score, doc1[:score], 1e-6
    assert_operator doc2[:score], :>, doc1[:score]

    # Case 2: OR query must not highlight or score an unsatisfied multi-term CJK clause fragment.
    index_document("3", title: "全文", content: "python")
    or_res = search("全文検索 python", operator: :or, highlight_opts: opts)[:results]
    assert_equal [ "3" ], or_res.map { |row| row[:id] }
    doc3 = or_res.first
    refute_includes doc3[:highlights], :title
    assert_equal "<mark>python</mark>", doc3[:highlights][:content]

    idf_python = Math.log(1 + ((3 - 1 + 0.5) / (1 + 0.5)))
    avg_content = (3 + 1 + 1) / 3.0
    expected_doc3_score = idf_python * ((1 * 2.2) / (1 + 1.2 * (0.25 + 0.75 * 1 / avg_content)))
    assert_in_delta expected_doc3_score, doc3[:score], 1e-6
  end

  test "field-restricted scoring does not leak BM25 score from unrequested fields" do
    index_document("1", title: "Ruby", content: "Python")
    index_document("2", title: "Ruby", content: "Ruby " * 50)

    title_only = search("Ruby", fields: [ :title ])[:results]
    scores = title_only.to_h { |row| [ row[:id], row[:score] ] }
    assert_in_delta scores["1"], scores["2"], 1e-9
  end

  test "BM25 IDF stays non-negative and preserves TF ordering when document_frequency exceeds document_count (U-3)" do
    index_document("low", title: "ruby", content: "alpha beta gamma delta")
    index_document("high", title: "ruby ruby ruby", content: "alpha beta")

    # Simulate drifted stats (e.g. concurrent delete between term and stat queries).
    ActiveSearchActiveRecord::Models::IndexStat.find_by!(
      index_name: @index.index_name.to_s,
      field: ActiveSearchActiveRecord::Adapter::DOCUMENT_COUNT_FIELD
    ).update_columns(document_count: 1)
    ActiveSearchActiveRecord::Models::Term.find_by!(
      index_name: @index.index_name.to_s,
      term: "ruby"
    ).update_columns(document_frequency: 5)

    results = search("ruby")[:results]
    assert_equal %w[high low], results.map { |row| row[:id] }
    assert_operator results.first[:score], :>, results.last[:score]
    assert_operator results.last[:score], :>=, 0.0
  end

  test "missing sort values sort last on both asc and desc" do
    index_document("1", title: "Ruby", account_id: 5)
    index_document("2", title: "Ruby")
    index_document("3", title: "Ruby", account_id: 1)

    assert_equal %w[3 1 2], search("Ruby", sort: [ { account_id: :asc } ])[:results].map { |row| row[:id] }
    assert_equal %w[1 3 2], search("Ruby", sort: [ { account_id: :desc } ])[:results].map { |row| row[:id] }
  end

  test "CLIENT_ERRORS and inspect_schema follow upstream adapter contract" do
    assert_equal [ ActiveRecord::StatementInvalid, ActiveRecord::ConnectionNotEstablished ],
      ActiveSearchActiveRecord::Adapter::CLIENT_ERRORS

    found = @adapter.inspect_schema(@index)
    assert found.found?

    ActiveRecord::Base.connection.drop_table :active_search_ar_documents
    missing = @adapter.inspect_schema(@index)
    assert missing.missing?

    assert_raises(ActiveSearch::AdapterError) { @adapter.drop_index(@index) }
  ensure
    unless ActiveRecord::Base.connection.data_source_exists?(:active_search_ar_documents)
      text_options = ActiveRecord::Base.connection.adapter_name.match?(/mysql/i) ? { limit: 16_777_215 } : {}
      ActiveRecord::Base.connection.create_table :active_search_ar_documents do |t|
        t.string :index_name, null: false
        t.string :document_id, null: false
        t.text :fields_json, **text_options
        t.text :field_lengths_json, **text_options
        t.timestamps
      end
      ActiveRecord::Base.connection.add_index :active_search_ar_documents, [ :index_name, :document_id ], unique: true
    end
  end

  test "inspect_schema reports unavailable on ConnectionNotEstablished" do
    @adapter.define_singleton_method(:observe_index) do |_index|
      raise ActiveRecord::ConnectionNotEstablished, "lost connection"
    end

    inspection = @adapter.inspect_schema(@index)
    assert inspection.unavailable?
    assert_match(/lost connection/, inspection.detail)
  ensure
    @adapter.singleton_class.remove_method(:observe_index) if @adapter.singleton_class.method_defined?(:observe_index, false)
  end

  test "perform_drop deletes index rows cleanly inside a transaction" do
    index_document("1", title: "Ruby", account_id: 1)
    index_document("2", title: "Rails", account_id: 2)

    @adapter.drop_index(@index)
    assert_equal 0, ActiveSearchActiveRecord::Models::Document.where(index_name: @index.index_name.to_s).count
    assert_equal 0, ActiveSearchActiveRecord::Models::Posting.count
    assert_equal 0, ActiveSearchActiveRecord::Models::FieldValue.count
    assert_equal 0, ActiveSearchActiveRecord::Models::Term.where(index_name: @index.index_name.to_s).count
    assert_equal 0, ActiveSearchActiveRecord::Models::IndexStat.where(index_name: @index.index_name.to_s).count
  end

  test "chunked IN queries preserve exact results with small chunk size" do
    @adapter.define_singleton_method(:query_chunk_size) { 2 }

    6.times do |i|
      index_document(i.to_s, title: "alpha beta gamma delta epsilon doc#{i}",
        content: "ruby rails guide common", account_id: i)
    end

    # Replace and remove across multiple chunks.
    @adapter.flush_batch(@index, [
      [ :add, [ document(id: "0", data: { title: "alpha beta gamma delta epsilon doc0", content: "ruby rails updated", account_id: 10 }, definition: @index.definition), nil ] ],
      [ :remove, [ "5", nil ] ]
    ])

    all_and = search("alpha beta gamma delta epsilon")
    assert_equal 5, all_and[:total]

    phrase = search('"alpha beta gamma delta"', highlight_opts: ActiveSearch::Highlighting::Options.new(true))
    assert_equal 5, phrase[:total]
    assert phrase[:results].all? { |row| row[:highlights][:title].include?("<mark>") }

    filtered = search("ruby", conditions: ActiveSearch::Conditions.new([
      ActiveSearch::Conditions::Condition.new(field: :account_id, value: 2..10)
    ]), sort: [ { account_id: :desc } ])
    assert_equal %w[0 4 3 2], filtered[:results].map { |row| row[:id] }

    prefix = search("doc*")
    assert_equal 5, prefix[:total]
  ensure
    @adapter.singleton_class.remove_method(:query_chunk_size) if @adapter.singleton_class.method_defined?(:query_chunk_size, false)
  end

  test "upsert_documents updates updated_at when replacing a document" do
    index_document("1", title: "Ruby", content: "First")
    doc = ActiveSearchActiveRecord::Models::Document.find_by!(document_id: "1")
    old_time = Time.utc(2020, 1, 1)
    doc.update_columns(created_at: old_time, updated_at: old_time)

    index_document("1", title: "Ruby", content: "Second")
    doc.reload
    assert_equal old_time.to_i, doc.created_at.to_i
    assert_operator doc.updated_at, :>, old_time
  end

  test "adapter routes connection checks and SQL escaping through Models::Base" do
    base_class = ActiveSearchActiveRecord::Models::Base
    original_connection = base_class.method(:connection)
    original_sanitize = base_class.method(:sanitize_sql_like)
    connection_calls = 0
    sanitize_calls = 0

    base_class.define_singleton_method(:connection) do
      connection_calls += 1
      original_connection.call
    end
    base_class.define_singleton_method(:sanitize_sql_like) do |*args|
      sanitize_calls += 1
      original_sanitize.call(*args)
    end

    assert @adapter.ping
    assert_operator connection_calls, :>=, 1

    index_document("1", title: "Ruby", content: "Guide")
    assert_equal 1, search("rub*")[:total]
    assert_operator sanitize_calls, :>=, 1
  ensure
    base_class.singleton_class.remove_method(:connection) if base_class.singleton_class.method_defined?(:connection, false)
    base_class.singleton_class.remove_method(:sanitize_sql_like) if base_class.singleton_class.method_defined?(:sanitize_sql_like, false)
  end

  test "indexes and searches single emoji, ZWJ sequence, skin tone, flag, keycap, and variation selector with exact matching" do
    index_document("1", title: "Launch 🔥", content: "Celebrate 👍🏽 with 👨‍👩‍👧‍👦 in 🇯🇵 step 1️⃣ ❤️")
    index_document("2", title: "Reply 👍", content: "Solo 👨 in 🇺🇸 step 1 ❤")
    index_document("3", title: "Keycap #️⃣ *️⃣", content: "Fullwidth １️⃣")

    assert_equal [ "1" ], search("🔥")[:results].map { |row| row[:id] }
    assert_equal [ "1" ], search("👨‍👩‍👧‍👦")[:results].map { |row| row[:id] }
    assert_equal [ "2" ], search("👨")[:results].map { |row| row[:id] }
    assert_equal [ "1" ], search("👍🏽")[:results].map { |row| row[:id] }
    assert_equal [ "2" ], search("👍")[:results].map { |row| row[:id] }
    assert_equal [ "1" ], search("🇯🇵")[:results].map { |row| row[:id] }
    assert_equal [ "2" ], search("🇺🇸")[:results].map { |row| row[:id] }
    assert_equal [ "1" ], search("❤️")[:results].map { |row| row[:id] }
    assert_equal [ "2" ], search("❤")[:results].map { |row| row[:id] }
    assert_equal %w[1 3], search("1️⃣")[:results].map { |row| row[:id] }.sort
    assert_equal [ "2" ], search("1")[:results].map { |row| row[:id] }
    assert_equal [ "3" ], search("#️⃣")[:results].map { |row| row[:id] }
    assert_equal [ "3" ], search("*️⃣")[:results].map { |row| row[:id] }

    # Mixed text + emoji AND and trailing * after emoji (exact).
    assert_equal [ "1" ], search("Launch 🔥")[:results].map { |row| row[:id] }
    assert_equal 0, search("Reply 🔥")[:total]
    assert_equal [ "1" ], search("🔥*")[:results].map { |row| row[:id] }
    assert_equal %w[1 3], search("1️⃣*")[:results].map { |row| row[:id] }.sort
  end

  test "searches and highlights mixed Japanese and emoji phrases with multi-codepoint offsets" do
    index_document("1", title: "全文🔥検索", content: "👨‍👩‍👧‍👦 と 🇯🇵 と 👍🏽 の 検索 １️⃣ ガイド")
    index_document("2", title: "全文 検索", content: "🔥")

    phrase = search('"全文🔥検索"', highlight_opts: ActiveSearch::Highlighting::Options.new(true))
    assert_equal [ "1" ], phrase[:results].map { |row| row[:id] }
    assert_equal "<mark>全文🔥検索</mark>", phrase[:results].first[:highlights][:title]

    opts = ActiveSearch::Highlighting::Options.new(true)
    zwj_hl = search("👨‍👩‍👧‍👦", highlight_opts: opts)[:results].first[:highlights][:content]
    assert_equal "<mark>👨‍👩‍👧‍👦</mark> と 🇯🇵 と 👍🏽 の 検索 １️⃣ ガイド", zwj_hl

    # Offsets for terms after multi-codepoint emoji clusters must stay exact.
    after_hl = search("検索", fields: [ :content ], highlight_opts: opts)[:results].first[:highlights][:content]
    assert_equal "👨‍👩‍👧‍👦 と 🇯🇵 と 👍🏽 の <mark>検索</mark> １️⃣ ガイド", after_hl

    # Keycap normalization highlights the original fullwidth source text cleanly.
    kc_hl = search("1️⃣", highlight_opts: opts)[:results].first[:highlights][:content]
    assert_equal "👨‍👩‍👧‍👦 と 🇯🇵 と 👍🏽 の 検索 <mark>１️⃣</mark> ガイド", kc_hl

    flag_hl = search("🇯🇵", highlight_opts: opts)[:results].first[:highlights][:content]
    assert_includes flag_hl, "<mark>🇯🇵</mark>"

    skin_hl = search("👍🏽", highlight_opts: opts)[:results].first[:highlights][:content]
    assert_includes skin_hl, "<mark>👍🏽</mark>"

    # field_length counts each emoji cluster as 1.
    row = ActiveSearchActiveRecord::Models::Document.find_by!(document_id: "1")
    lengths = JSON.parse(row.field_lengths_json)
    assert_equal 5, lengths["title"]
    assert_equal 12, lengths["content"]
  end

  test "character snippets do not split multi-codepoint emoji grapheme clusters" do
    index_document("1", title: "emoji", content: "aaa👨‍👩‍👧‍👦🇯🇵👍🏽1️⃣🔥bbb")
    options = ActiveSearch::Highlighting::Options.new(content: { snippet: { characters: 3 } })

    fragment = search("🇯🇵", highlight_opts: options)[:results].first[:highlights][:content]
    assert_equal "#{ActiveSearch::Highlighting::SNIPPET_ELLIPSIS}👨‍👩‍👧‍👦<mark>🇯🇵</mark>👍🏽#{ActiveSearch::Highlighting::SNIPPET_ELLIPSIS}", fragment

    kc_options = ActiveSearch::Highlighting::Options.new(content: { snippet: { characters: 2 } })
    kc_fragment = search("1️⃣", highlight_opts: kc_options)[:results].first[:highlights][:content]
    assert_equal "#{ActiveSearch::Highlighting::SNIPPET_ELLIPSIS}👍🏽<mark>1️⃣</mark>#{ActiveSearch::Highlighting::SNIPPET_ELLIPSIS}", kc_fragment
  end

  test "ignores standalone marks and matches/highlights IVS CJK bigrams without position drift (V-1)" do
    index_document("1", title: "葛\u{E0100}飾 検索", content: "☀️ ⚠️ ❤️ \u0301abc")
    opts = ActiveSearch::Highlighting::Options.new(true)

    [ "\uFE0F", "\u0301", "\u{E0100}", "★\uFE0F" ].each do |query|
      assert_equal 0, search(query)[:total], "expected 0 results for #{query.inspect}"
    end

    # Normal spelling matches IVS CJK bigram and preserves offsets for following tokens.
    ivs_res = search("葛飾", highlight_opts: opts)[:results]
    assert_equal [ "1" ], ivs_res.map { |row| row[:id] }
    assert_equal "<mark>葛\u{E0100}飾</mark> 検索", ivs_res.first[:highlights][:title]

    single_first = search("葛", highlight_opts: opts)[:results].first[:highlights][:title]
    assert_equal "<mark>葛\u{E0100}</mark>飾 検索", single_first

    single_second = search("飾", highlight_opts: opts)[:results].first[:highlights][:title]
    assert_equal "葛\u{E0100}<mark>飾</mark> 検索", single_second

    phrase_after = search('"葛飾 検索"', highlight_opts: opts)[:results]
    assert_equal [ "1" ], phrase_after.map { |row| row[:id] }
    assert_equal "<mark>葛\u{E0100}飾</mark> <mark>検索</mark>", phrase_after.first[:highlights][:title]

    # Leading combining mark does not join or highlight with the following word.
    abc_hl = search("abc", highlight_opts: opts)[:results].first[:highlights][:content]
    assert_equal "☀️ ⚠️ ❤️ \u0301<mark>abc</mark>", abc_hl

    # field_length ignores IVS selector inside CJK run.
    row = ActiveSearchActiveRecord::Models::Document.find_by!(document_id: "1")
    lengths = JSON.parse(row.field_lengths_json)
    assert_equal 4, lengths["title"]
  end

  test "highlighting composes Hangul compatibility and halfwidth jamo like Tokenizer#normalize (V-2)" do
    opts = ActiveSearch::Highlighting::Options.new(true)
    index_document(
      "1",
      title: "\u1100\u314F ruby",
      content: "\u3131\u314F\u3133 \u1100\uFFC2 \uAC00\uFFA3 \u3260\u314F a\u314F"
    )

    # Exact Hangul syllable highlight and following phrase position stay aligned.
    ga = search("가", fields: [ :title ], highlight_opts: opts)[:results]
    assert_equal [ "1" ], ga.map { |row| row[:id] }
    assert_equal "<mark>\u1100\u314F</mark> ruby", ga.first[:highlights][:title]

    phrase = search('"가 ruby"', fields: [ :title ], highlight_opts: opts)[:results]
    assert_equal [ "1" ], phrase.map { |row| row[:id] }
    assert_equal "<mark>\u1100\u314F</mark> <mark>ruby</mark>", phrase.first[:highlights][:title]

    open_marker = ActiveSearch::Highlighting::STORE_OPEN_MARKER
    close_marker = ActiveSearch::Highlighting::STORE_CLOSE_MARKER
    assert_equal "\u1100\u314F #{open_marker}ruby#{close_marker}",
      @adapter.send(:mark_matches, "\u1100\u314F ruby", nil, term_positions: { "ruby" => [ 1 ] })

    # Compatibility L+V+T, halfwidth V/T, and circled Hangul L+V all compose identically to NFKC.
    assert_includes search("갃", highlight_opts: opts)[:results].first[:highlights][:content], "<mark>\u3131\u314F\u3133</mark>"
    assert_includes search("갃", highlight_opts: opts)[:results].first[:highlights][:content], "<mark>\uAC00\uFFA3</mark>"
    assert_includes search("가", fields: [ :content ], highlight_opts: opts)[:results].first[:highlights][:content], "<mark>\u1100\uFFC2</mark>"
    assert_includes search("가", fields: [ :content ], highlight_opts: opts)[:results].first[:highlights][:content], "<mark>\u3260\u314F</mark>"

    # Non-composable trailing compatibility vowel does not get swallowed into the preceding token highlight.
    assert_includes search("a", fields: [ :content ], highlight_opts: opts)[:results].first[:highlights][:content], "<mark>a</mark>\u314F"
  end
end
