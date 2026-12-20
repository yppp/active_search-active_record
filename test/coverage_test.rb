require "test_helper"

class CoverageTest < ActiveSearchActiveRecordTest
  def setup
    super
    @index = define_index(:coverage_articles) do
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
    end
    @adapter = ActiveSearchActiveRecord::Adapter.new
  end

  def index_document(id, data = nil, adapter: @adapter, **fields)
    data ||= fields
    adapter.add(@index, document(id: id, data: data, definition: @index.definition))
  end

  def search(query = nil, adapter: @adapter, **options)
    adapter.search(@index, ActiveSearch::QueryContext.new(query: query, **options))
  end

  def search_ids(query = nil, **options)
    search(query, **options)[:results].map { |row| row[:id] }
  end

  def condition(field, value, **options)
    ActiveSearch::Conditions.new([
      ActiveSearch::Conditions::Condition.new(field: field, value: value, **options)
    ])
  end

  test "term frequency and weighted fields affect relevance" do
    index_document("1", title: "Ruby", content: "Guide")
    index_document("2", title: "Guide", content: "Ruby Ruby Ruby")

    ordinary = search("Ruby")[:results].map { |row| row[:id] }
    assert_equal "2", ordinary.first

    weighted_adapter = ActiveSearchActiveRecord::Adapter.new(field_weights: { title: 3.0 })
    weighted = search_ids("Ruby", adapter: weighted_adapter)
    assert_equal "1", weighted.first
  end

  test "BM25 length normalization prefers a shorter document" do
    index_document("1", title: "Short", content: "Ruby")
    index_document("2", title: "Long", content: ( "padding " * 80 ) + "Ruby")

    results = search("Ruby")[:results]
    assert_equal "1", results.first[:id]
    assert_operator results.first[:score], :>, results.last[:score]
  end

  test "score_documents guards against nil field_lengths_json" do
    index_document("1", title: "Ruby", content: "Guide")
    ActiveSearchActiveRecord::Models::Document.where(document_id: "1").update_all(field_lengths_json: nil)

    results = search("Ruby")[:results]
    assert_equal [ "1" ], results.map { |row| row[:id] }
    assert_operator results.first[:score], :>, 0
  end

  test "BM25 length normalization uses real avgdl instead of falling back to 1.0" do
    index_document("101", title: "doc", content: "ruby alpha beta gamma delta")
    index_document("102", title: "doc", content: ( "ruby " * 5 ) + ( "alpha " * 45 ))
    8.times do |i|
      index_document((200 + i).to_s, title: "doc", content: "alpha " * 55)
    end

    # avgdl(content) = (5 + 50 + 8 * 55) / 10 = 49.5
    averages = @adapter.send(:average_lengths, @index.index_name.to_s, [ :title, :content ])
    assert_in_delta 49.5, averages["content"], 1e-9

    results = search("ruby")[:results]
    assert_equal %w[102 101], results.map { |row| row[:id] }

    idf = Math.log(1 + ((10 - 2 + 0.5) / (2 + 0.5)))
    expected_102 = idf * ((5 * 2.2) / (5 + 1.2 * (0.25 + 0.75 * 50 / 49.5)))
    expected_101 = idf * ((1 * 2.2) / (1 + 1.2 * (0.25 + 0.75 * 5 / 49.5)))
    scores = results.to_h { |row| [ row[:id], row[:score] ] }
    assert_in_delta expected_102, scores["102"], 1e-6
    assert_in_delta expected_101, scores["101"], 1e-6
    assert_operator scores["102"], :>, scores["101"]
  end

  test "individual write and delete invalidate the BM25 field-average cache" do
    index_document("1", title: "Short", content: "alpha")
    index_document("2", title: "Match", content: "alpha beta gamma delta Ruby")

    # Populate cache before subsequent individual write/delete calls.
    search("Ruby")
    assert_in_delta 3.0, @adapter.send(:average_lengths, @index.index_name.to_s, [ :content ])["content"], 0.001

    index_document("3", title: "Long", content: ( "padding " * 99 ) + "Ruby")
    assert_in_delta 35.333, @adapter.send(:average_lengths, @index.index_name.to_s, [ :content ])["content"], 0.01
    after_write_scores = search("Ruby")[:results].to_h { |row| [ row[:id], row[:score] ] }
    fresh_after_write = search("Ruby", adapter: ActiveSearchActiveRecord::Adapter.new)[:results]
      .to_h { |row| [ row[:id], row[:score] ] }
    after_write_scores.each do |id, score|
      assert_in_delta fresh_after_write.fetch(id), score, 1e-9
    end

    @adapter.remove(@index, "3")
    assert_in_delta 3.0, @adapter.send(:average_lengths, @index.index_name.to_s, [ :content ])["content"], 0.001
    after_delete_scores = search("Ruby")[:results].to_h { |row| [ row[:id], row[:score] ] }
    fresh_after_delete = search("Ruby", adapter: ActiveSearchActiveRecord::Adapter.new)[:results]
      .to_h { |row| [ row[:id], row[:score] ] }
    after_delete_scores.each do |id, score|
      assert_in_delta fresh_after_delete.fetch(id), score, 1e-9
    end
  end

  test "incremental index stats stay fresh across adapters and across replace and remove deltas" do
    reader = ActiveSearchActiveRecord::Adapter.new
    writer = ActiveSearchActiveRecord::Adapter.new
    index_name = @index.index_name.to_s

    index_document("1", title: "Ruby one", content: "alpha beta", adapter: writer)
    assert_in_delta 2.0, reader.send(:average_lengths, index_name, [ :title, :content ])["title"], 0.001
    assert_in_delta 2.0, reader.send(:average_lengths, index_name, [ :title, :content ])["content"], 0.001

    # Replace document 1 removing :content and extending :title; add doc 2 with empty :content.
    index_document("1", title: "Ruby one two three", adapter: writer)
    index_document("2", title: "Ruby", content: "", adapter: writer)

    stats = ActiveSearchActiveRecord::Models::IndexStat.where(index_name: index_name).pluck(:field, :document_count, :length_sum)
      .to_h { |field, count, sum| [ field, [ count, sum ] ] }
    assert_equal [ 2, 0 ], stats[ActiveSearchActiveRecord::Adapter::DOCUMENT_COUNT_FIELD]
    assert_equal [ 2, 5 ], stats["title"]
    assert_equal [ 1, 0 ], stats["content"]

    averages = reader.send(:average_lengths, index_name, [ :title, :content ])
    assert_in_delta 2.5, averages["title"], 0.001
    # Matches pre-stats average_lengths semantics: count=1, sum=0 => 0.0 (BM25 clamps via [average, 1].max).
    assert_in_delta 0.0, averages["content"], 0.001

    writer.remove(@index, "1")
    stats_after = ActiveSearchActiveRecord::Models::IndexStat.where(index_name: index_name).pluck(:field, :document_count, :length_sum)
      .to_h { |field, count, sum| [ field, [ count, sum ] ] }
    assert_equal [ 1, 0 ], stats_after[ActiveSearchActiveRecord::Adapter::DOCUMENT_COUNT_FIELD]
    assert_equal [ 1, 1 ], stats_after["title"]
    assert_equal [ 1, 0 ], stats_after["content"]

    # Reader immediately sees writer's score without touching writer instance.
    reader_scores = search("Ruby", adapter: reader)[:results].to_h { |row| [ row[:id], row[:score] ] }
    writer_scores = search("Ruby", adapter: writer)[:results].to_h { |row| [ row[:id], row[:score] ] }
    assert_equal writer_scores.keys, reader_scores.keys
    reader_scores.each { |id, score| assert_in_delta writer_scores[id], score, 1e-9 }
  end

  test "quoted Japanese phrases require consecutive characters in one field" do
    index_document("1", title: "全文検索", content: "別")
    index_document("2", title: "全文と検索", content: "別")

    assert_equal 1, search('"全文検索"')[:total]
  end

  test "prefix search returns a relevance score" do
    index_document("1", title: "Programming", content: "Guide")

    assert_operator search("prog*")[:results].first[:score], :>, 0
  end

  test "prefix scoring includes terms matching every prefix clause" do
    index_document("1", title: "Programming Alpha", content: "Text")
    index_document("2", title: "Programming Guide", content: "Text")

    results = search("prog* guid*", operator: :or)[:results]
    scores = results.to_h { |row| [ row[:id], row[:score] ] }

    assert_equal "2", results.first[:id]
    assert_operator scores["2"], :>, scores["1"]

    single_prefix_score = search("prog*")[:results].find { |row| row[:id] == "2" }[:score]
    overlapping_prefix_score = search("pro* prog*")[:results].find { |row| row[:id] == "2" }[:score]
    assert_in_delta single_prefix_score, overlapping_prefix_score, 1e-9
  end

  test "delete of a missing document is a no-op" do
    assert_nil @adapter.remove(@index, "absent")
    assert_equal 0, ActiveSearchActiveRecord::Models::Document.count
  end

  test "batch flush applies mixed adds and removes" do
    index_document("1", title: "Keep Ruby", content: "Batch")
    index_document("2", title: "Remove Ruby", content: "Batch")
    added = document(id: "3", data: { title: "Add Ruby", content: "Batch" }, definition: @index.definition)

    @adapter.flush_batch(@index, [
      [ :add, [ added, nil ] ],
      [ :remove, [ "2", nil ] ]
    ])

    assert_equal %w[1 3], search_ids("Ruby").sort
  end

  test "remove by filter removes matching documents and leaves the rest" do
    index_document("1", title: "Keep Ruby", content: "Batch", account_id: 1)
    index_document("2", title: "Drop Ruby", content: "Batch", account_id: 2)
    index_document("3", title: "Drop Ruby", content: "Batch", account_id: 2)

    removed = @adapter.remove_by_filter(@index,
      ActiveSearch::QueryContext.new(conditions: condition(:account_id, 2)))

    assert_equal 2, removed
    assert_equal [ "1" ], search_ids("Ruby")
  end

  test "filters distinguish an empty positive array from an empty rejection" do
    index_document("1", title: "Ruby", content: "Guide", account_id: 1)

    assert_equal 0, search("Ruby", conditions: condition(:account_id, []))[:total]
    assert_equal 1, search("Ruby", conditions: condition(:account_id, [], negated: true))[:total]
  end

  test "filters support missing values and value plus missing" do
    index_document("1", title: "Ruby", content: "Guide", status: "published")
    index_document("2", title: "Ruby", content: "Guide")

    assert_equal 1, search("Ruby", conditions: condition(:status, nil, include_missing: true))[:total]
    assert_equal 2, search("Ruby", conditions: condition(:status, [ "published", nil ], include_missing: true))[:total]
    assert_equal 1, search("Ruby", conditions: condition(:status, nil, include_missing: true, negated: true))[:total]
  end

  test "range filters support open and exclusive bounds" do
    index_document("1", title: "Ruby", content: "Guide", account_id: 1)
    index_document("2", title: "Ruby", content: "Guide", account_id: 5)
    index_document("3", title: "Ruby", content: "Guide", account_id: 10)

    assert_equal 2, search("Ruby", conditions: condition(:account_id, 5..))[:total]
    assert_equal 1, search("Ruby", conditions: condition(:account_id, ...5))[:total]
    assert_equal 2, search("Ruby", conditions: condition(:account_id, 1...10))[:total]
  end

  test "a range on a multiple field matches any member in the range" do
    index_document("1", title: "Ruby", content: "Guide", tag_ids: [ 2, 8 ])

    assert_equal 1, search("Ruby", conditions: condition(:tag_ids, 5..10))[:total]
  end

  test "sorts strings and times ascending and descending with deterministic ties" do
    index_document("1", title: "Ruby", content: "Guide", status: "b", published_at: Time.utc(2024, 2, 1))
    index_document("2", title: "Ruby", content: "Guide", status: "a", published_at: Time.utc(2024, 1, 1))
    index_document("3", title: "Ruby", content: "Guide", status: "a", published_at: Time.utc(2024, 1, 1))

    ascending = search_ids("Ruby", sort: [ { status: :asc } ])
    descending = search_ids("Ruby", sort: [ { status: :desc } ])

    assert_equal %w[2 3 1], ascending
    assert_equal %w[1 2 3], descending
  end

  test "sorts descending text and numeric fields" do
    index_document("1", title: "Ruby", content: "Guide", account_id: 2)
    index_document("2", title: "Ruby", content: "Guide", account_id: 8)

    assert_equal %w[2 1], search_ids("Ruby", sort: [ { account_id: :desc } ])
  end

  test "hit fields round trip datetime microseconds and multiple values" do
    time = Time.utc(2024, 1, 2, 3, 4, 5, 123_456)
    index_document("1", title: "Ruby", content: "Guide", published_at: time,
      tag_ids: [ 1, 2 ], labels: [ "a", "b" ])

    response = search("Ruby")
    raw_fields = response[:results].first[:fields]
    assert_equal time.iso8601(6), raw_fields[:published_at]
    assert_equal [ 1, 2 ], raw_fields[:tag_ids]
    assert_equal [ "a", "b" ], raw_fields[:labels]

    # Upstream ActiveSearch::Results applies adapter#type_casters.
    hit_holder = Struct.new(:id, :hit)
    record = hit_holder.new("1", nil)
    source = Struct.new(:record) do
      def records_for(_ids) = [ record ]
      def id_for(rec) = rec.id
    end.new(record)
    results = ActiveSearch::Results.new(
      response[:results],
      total: response[:total],
      definition: @index.definition,
      source: source,
      type_casters: @adapter.type_casters
    )
    casted = results.first.hit.fields
    assert_equal time, casted[:published_at]
    assert_equal [ 1, 2 ], casted[:tag_ids]
    assert_equal [ "a", "b" ], casted[:labels]
  end

  test "search honors hit_fields selection via upstream projection" do
    time = Time.utc(2024, 1, 2, 3, 4, 5, 123_456)
    index_document("1", title: "Ruby", content: "Guide", account_id: 7, published_at: time)

    selected = search("Ruby", hit_fields: [ :title, :account_id ])
    assert_equal({ title: "Ruby", account_id: 7 }, selected[:results].first[:fields])

    datetime_only = search("Ruby", hit_fields: [ :published_at ])
    assert_equal({ published_at: time.iso8601(6) }, datetime_only[:results].first[:fields])

    empty = search("Ruby", hit_fields: [])
    assert_equal({}, empty[:results].first[:fields])
  end

  test "highlight supports custom markers and leaves unmatched fields absent" do
    index_document("1", title: "Ruby Guide", content: "No match here")
    options = ActiveSearch::Highlighting::Options.new(
      title: { markers: [ "<em>", "</em>" ] },
      content: { markers: [ "<em>", "</em>" ] }
    )

    highlights = search("Ruby", highlight_opts: options)[:results].first[:highlights]
    assert_equal "<em>Ruby</em> Guide", highlights[:title]
    refute_includes highlights, :content
  end

  test "highlight snippets honor word and character units" do
    index_document("1", title: "Ruby Guide", content: ( "alpha " * 30 ) + "Ruby" + ( " omega" * 30 ))

    word_options = ActiveSearch::Highlighting::Options.new(
      content: { snippet: { words: 4 } }
    )
    character_options = ActiveSearch::Highlighting::Options.new(
      content: { snippet: { characters: 40 } }
    )

    words = search("Ruby", highlight_opts: word_options)[:results].first[:highlights][:content]
    characters = search("Ruby", highlight_opts: character_options)[:results].first[:highlights][:content]

    assert_includes words, "<mark>Ruby</mark>"
    assert_includes characters, "<mark>Ruby</mark>"
    assert_operator words.length, :<, characters.length
  end

  test "write delete flush and search raise the documented error when tables are missing" do
    # Warm the schema observation cache so write/flush/search cannot rely on observe_index alone.
    @adapter.observed_schema(@index)
    ActiveRecord::Base.connection.drop_table :active_search_ar_documents

    write_error = assert_raises(ActiveSearch::AdapterError) do
      index_document("1", title: "Ruby")
    end
    assert_kind_of ActiveRecord::StatementInvalid, write_error.cause
    assert_match(/active_search_ar_documents/, write_error.cause.message)
    assert_match(/rails generate active_search_active_record:install/, write_error.cause.message)
    assert @adapter.missing_index?(write_error)

    delete_error = assert_raises(ActiveSearch::AdapterError) do
      @adapter.remove(@index, "1")
    end
    assert_kind_of ActiveRecord::StatementInvalid, delete_error.cause
    assert_match(/active_search_ar_documents/, delete_error.cause.message)
    assert_match(/rails generate active_search_active_record:install/, delete_error.cause.message)
    assert @adapter.missing_index?(delete_error)

    flush_remove_error = assert_raises(ActiveSearch::AdapterError) do
      @adapter.flush_batch(@index, [ [ :remove, [ "1", nil ] ] ])
    end
    assert_kind_of ActiveRecord::StatementInvalid, flush_remove_error.cause
    assert_match(/active_search_ar_documents/, flush_remove_error.cause.message)
    assert_match(/rails generate active_search_active_record:install/, flush_remove_error.cause.message)
    assert @adapter.missing_index?(flush_remove_error)

    doc = document(id: "2", data: { title: "Ruby" }, definition: @index.definition)
    flush_add_error = assert_raises(ActiveSearch::AdapterError) do
      @adapter.flush_batch(@index, [ [ :add, [ doc, nil ] ] ])
    end
    assert_kind_of ActiveRecord::StatementInvalid, flush_add_error.cause
    assert_match(/active_search_ar_documents/, flush_add_error.cause.message)
    assert_match(/rails generate active_search_active_record:install/, flush_add_error.cause.message)
    assert @adapter.missing_index?(flush_add_error)

    search_error = assert_raises(ActiveSearch::AdapterError) do
      search("Ruby")
    end
    assert_kind_of ActiveRecord::StatementInvalid, search_error.cause
    assert_match(/active_search_ar_documents/, search_error.cause.message)
    assert_match(/rails generate active_search_active_record:install/, search_error.cause.message)
    assert @adapter.missing_index?(search_error)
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

  test "write retries on RecordNotUnique inside a savepoint and succeeds" do
    index_document("1", title: "Old", content: "One")
    original = @adapter.method(:replace_documents)
    attempts = 0
    @adapter.define_singleton_method(:replace_documents) do |*args, **kwargs|
      attempts += 1
      if attempts == 1
        original.call(*args, **kwargs)
        raise ActiveRecord::RecordNotUnique, "duplicate posting"
      end
      original.call(*args, **kwargs)
    end

    ActiveRecord::Base.transaction do
      index_document("1", title: "New", content: "Two")
    end

    assert_equal 2, attempts
    assert_equal 0, search("Old")[:total]
    assert_equal [ "1" ], search_ids("New")
    assert_equal 0, ActiveSearchActiveRecord::Models::Term.find_by(term: "old").document_frequency
    assert_equal 1, ActiveSearchActiveRecord::Models::Term.find_by(term: "new").document_frequency
  ensure
    @adapter.singleton_class.remove_method(:replace_documents) if @adapter.singleton_class.method_defined?(:replace_documents, false)
  end

  test "write stops retrying on Deadlocked after the retry limit and preserves existing rows" do
    index_document("1", title: "Keep", content: "Safe")
    attempts = 0
    @adapter.define_singleton_method(:replace_documents) do |*_args, **_kwargs|
      attempts += 1
      raise ActiveRecord::Deadlocked, "deadlock"
    end

    error = assert_raises(ActiveSearch::AdapterError) do
      index_document("1", title: "Broken", content: "Nope")
    end
    assert_kind_of ActiveRecord::Deadlocked, error.cause

    assert_equal ActiveSearchActiveRecord::Adapter::MAX_WRITE_RETRIES + 1, attempts
    assert_equal [ "1" ], search_ids("Keep")
    assert_equal 0, search("Broken")[:total]
  ensure
    @adapter.singleton_class.remove_method(:replace_documents) if @adapter.singleton_class.method_defined?(:replace_documents, false)
  end

  test "write retries boundedly on SQLite busy StatementTimeout but not generic StatementTimeout" do
    index_document("1", title: "Old", content: "One")
    original = @adapter.method(:replace_documents)
    attempts = 0
    busy_cause = Object.new
    busy_class = Struct.new(:name).new("SQLite3::BusyException")
    busy_cause.define_singleton_method(:class) { busy_class }

    @adapter.define_singleton_method(:replace_documents) do |*args, **kwargs|
      attempts += 1
      # Exceed MAX_WRITE_RETRIES to confirm the SQLite busy budget is separate.
      if attempts <= ActiveSearchActiveRecord::Adapter::MAX_WRITE_RETRIES + 2
        err = ActiveRecord::StatementTimeout.new("SQLite3::BusyException: database is locked")
        err.define_singleton_method(:cause) { busy_cause }
        raise err
      end
      original.call(*args, **kwargs)
    end

    index_document("1", title: "New", content: "Two")
    assert_equal ActiveSearchActiveRecord::Adapter::MAX_WRITE_RETRIES + 3, attempts
    assert_equal [ "1" ], search_ids("New")

    generic_attempts = 0
    @adapter.define_singleton_method(:replace_documents) do |*_args, **_kwargs|
      generic_attempts += 1
      raise ActiveRecord::StatementTimeout, "query timeout"
    end

    error = assert_raises(ActiveSearch::AdapterError) do
      index_document("1", title: "Broken", content: "Nope")
    end
    assert_kind_of ActiveRecord::StatementTimeout, error.cause
    assert_equal 1, generic_attempts
  ensure
    @adapter.singleton_class.remove_method(:replace_documents) if @adapter.singleton_class.method_defined?(:replace_documents, false)
  end
end
