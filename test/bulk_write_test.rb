require "test_helper"

class BulkWriteTest < ActiveSearchActiveRecordTest
  def setup
    super
    @index = define_index(:bulk_articles) do
      text :title
      text :content
      integer :account_id
      string :status
      float :price
      boolean :featured
    end
    @adapter = ActiveSearchActiveRecord::Adapter.new
  end

  def document(id, data)
    ActiveSearch::Document.new(id: id, data: data, definition: @index.definition)
  end

  test "bulk flush applies adds and removes and keeps frequencies exact" do
    @adapter.flush_batch(@index, [
      [ :add, [ document("1", { title: "Ruby", content: "One" }), nil ] ],
      [ :add, [ document("2", { title: "Ruby Rails", content: "Two" }), nil ] ]
    ])
    assert_equal 2, ActiveSearchActiveRecord::Models::Term.find_by(term: "ruby").document_frequency

    @adapter.flush_batch(@index, [
      [ :remove, [ "1", nil ] ],
      [ :add, [ document("3", { title: "Python", content: "Three" }), nil ] ]
    ])
    assert_equal 1, ActiveSearchActiveRecord::Models::Term.find_by(term: "ruby").document_frequency
    assert_equal 0, ActiveSearchActiveRecord::Models::Term.find_by(term: "one").document_frequency
    assert_equal 1, ActiveSearchActiveRecord::Models::Term.find_by(term: "python").document_frequency
    assert_equal 1, @adapter.search(@index, ActiveSearch::QueryContext.new(query: "Ruby"))[:total]
  end

  test "bulk flush replaces a document without stale postings" do
    @adapter.flush_batch(@index, [
      [ :add, [ document("1", { title: "Ruby", content: "Old", account_id: 2 }), nil ] ]
    ])
    @adapter.flush_batch(@index, [
      [ :add, [ document("1", { title: "Python", content: "New", account_id: 3 }), nil ] ]
    ])

    assert_equal 0, @adapter.search(@index, ActiveSearch::QueryContext.new(query: "Ruby"))[:total]
    assert_equal 0, ActiveSearchActiveRecord::Models::Term.find_by(term: "ruby").document_frequency
    assert_equal 1, ActiveSearchActiveRecord::Models::Term.find_by(term: "python").document_frequency
    assert_equal [ 3 ], ActiveSearchActiveRecord::Models::FieldValue.where(field: "account_id").pluck(:integer_value)
  end

  test "one term in two fields counts once per document" do
    @adapter.flush_batch(@index, [
      [ :add, [ document("1", { title: "Ruby", content: "Ruby" }), nil ] ]
    ])
    assert_equal 1, ActiveSearchActiveRecord::Models::Term.find_by(term: "ruby").document_frequency
    assert_equal 2, ActiveSearchActiveRecord::Models::Posting.where(field: [ "title", "content" ]).count

    # Removing the term from one field keeps document_frequency at 1.
    @adapter.flush_batch(@index, [
      [ :add, [ document("1", { title: "Ruby", content: "Other" }), nil ] ]
    ])
    assert_equal 1, ActiveSearchActiveRecord::Models::Term.find_by(term: "ruby").document_frequency
    assert_equal 1, ActiveSearchActiveRecord::Models::Term.find_by(term: "other").document_frequency
    assert_equal 1, ActiveSearchActiveRecord::Models::Posting.joins(:term)
      .where(active_search_ar_terms: { term: "ruby" }, field: [ "title", "content" ]).count
  end

  test "empty flush is a no-op and superseded add leaves no dead term row" do
    assert_nil @adapter.flush_batch(@index, [])

    @adapter.flush_batch(@index, [
      [ :add, [ document("tmp", { title: "Ephemeral", content: "Gone" }), nil ] ],
      [ :remove, [ "tmp", nil ] ]
    ])
    assert_nil ActiveSearchActiveRecord::Models::Term.find_by(term: "ephemeral")
    assert_equal 0, ActiveSearchActiveRecord::Models::Document.count
  end

  test "replace_documents retries when a row is deleted between stub insert and lock (F10)" do
    original_lock = @adapter.method(:lock_document_rows)
    lock_attempts = 0
    @adapter.define_singleton_method(:lock_document_rows) do |*args, **kwargs|
      lock_attempts += 1
      # Simulate another transaction deleting the stub before lock acquisition.
      if lock_attempts == 1
        ActiveSearchActiveRecord::Models::Document.where(document_id: "raced").delete_all
        return []
      end
      original_lock.call(*args, **kwargs)
    end

    @adapter.add(@index, document("raced", { title: "Ruby", content: "Race" }))

    assert_equal 2, lock_attempts
    assert_equal 1, @adapter.search(@index, ActiveSearch::QueryContext.new(query: "Ruby"))[:total]
    assert_equal 1, ActiveSearchActiveRecord::Models::Term.find_by!(term: "ruby").document_frequency
    stat = ActiveSearchActiveRecord::Models::IndexStat.find_by!(
      index_name: @index.index_name.to_s,
      field: ActiveSearchActiveRecord::Adapter::DOCUMENT_COUNT_FIELD
    )
    assert_equal 1, stat.document_count
  ensure
    @adapter.singleton_class.remove_method(:lock_document_rows) if @adapter.singleton_class.method_defined?(:lock_document_rows, false)
  end

  test "replace_documents raises StatementInvalid wrapped in AdapterError on document_id collation collision instead of KeyError (S2)" do
    upsert_called = false
    @adapter.define_singleton_method(:lock_document_rows) do |_index_name, _doc_ids|
      [ [ 42, "abc", "{}" ] ]
    end
    @adapter.define_singleton_method(:upsert_documents) do |_payloads|
      upsert_called = true
    end

    error = assert_raises(ActiveSearch::AdapterError) do
      @adapter.add(@index, document("ABC", { title: "Upper", content: "Collision" }))
    end
    assert_instance_of ActiveRecord::StatementInvalid, error.cause
    assert_match(/document_id/, error.cause.message)
    assert_match(/utf8mb4_bin/, error.cause.message)
    assert_match(/locked abc/, error.cause.message)
    refute upsert_called, "Expected collision check to abort before upsert_documents"
  ensure
    @adapter.singleton_class.remove_method(:lock_document_rows) if @adapter.singleton_class.method_defined?(:lock_document_rows, false)
    @adapter.singleton_class.remove_method(:upsert_documents) if @adapter.singleton_class.method_defined?(:upsert_documents, false)
  end

  test "lock_document_rows locks in global id order across chunks (F11)" do
    # Insert so document_id order ("a".."f") is reversed relative to integer primary key id order.
    %w[f e d c b a].each do |doc_id|
      @adapter.add(@index, document(doc_id, { title: "Ruby", content: doc_id }))
    end
    @adapter.define_singleton_method(:query_chunk_size) { 2 }

    id_by_doc_id = ActiveSearchActiveRecord::Models::Document.pluck(:document_id, :id).to_h
    expected_sorted_ids = id_by_doc_id.values.sort
    locked_order = []
    original_pluck = @adapter.method(:pluck_in_chunks)
    @adapter.define_singleton_method(:pluck_in_chunks) do |scope, column, values, *pluck_columns|
      locked_order.concat(values.to_a) if column == :id && scope.to_sql.include?("ORDER BY")
      original_pluck.call(scope, column, values, *pluck_columns)
    end

    rows = @adapter.send(:lock_document_rows, @index.index_name.to_s, %w[a b c d e f])
    assert_equal expected_sorted_ids, locked_order
    assert_equal expected_sorted_ids, rows.map(&:first)
  ensure
    @adapter.singleton_class.remove_method(:query_chunk_size) if @adapter.singleton_class.method_defined?(:query_chunk_size, false)
    @adapter.singleton_class.remove_method(:pluck_in_chunks) if @adapter.singleton_class.method_defined?(:pluck_in_chunks, false)
  end

  test "lock_document_rows re-reads missing document_ids with a lock across chunks (U-2)" do
    %w[a b c d].each do |doc_id|
      @adapter.add(@index, document(doc_id, { title: "Ruby", content: doc_id }))
    end
    @adapter.define_singleton_method(:query_chunk_size) { 2 }

    id_by_doc_id = ActiveSearchActiveRecord::Models::Document.pluck(:document_id, :id).to_h
    expected_sorted_ids = id_by_doc_id.values.sort
    calls = []
    original_pluck = @adapter.method(:pluck_in_chunks)
    @adapter.define_singleton_method(:pluck_in_chunks) do |scope, column, values, *pluck_columns|
      locked = !!scope.lock_value
      calls << [ column, locked, values.to_a ]
      result = original_pluck.call(scope, column, values, *pluck_columns)
      if column == :document_id && !locked
        # Simulate a REPEATABLE READ snapshot missing a concurrently committed row.
        result.reject { |doc_id, _id| doc_id == "d" }
      else
        result
      end
    end

    rows = @adapter.send(:lock_document_rows, @index.index_name.to_s, %w[a b c d])
    assert_equal [ [ :document_id, true, [ "d" ] ] ],
      calls.select { |col, locked, _vals| col == :document_id && locked }
    assert_equal expected_sorted_ids, rows.map(&:first)
    assert_equal [ :id, true, expected_sorted_ids ],
      calls.find { |col, locked, _vals| col == :id && locked }

    # Also verify snapshot missing all rows still resolves via locking re-read.
    calls.clear
    @adapter.define_singleton_method(:pluck_in_chunks) do |scope, column, values, *pluck_columns|
      locked = !!scope.lock_value
      calls << [ column, locked, values.to_a ]
      if column == :document_id && !locked
        []
      else
        original_pluck.call(scope, column, values, *pluck_columns)
      end
    end

    all_rows = @adapter.send(:lock_document_rows, @index.index_name.to_s, %w[a b c d])
    assert_equal [ [ :document_id, true, %w[a b c d] ] ],
      calls.select { |col, locked, _vals| col == :document_id && locked }
    assert_equal expected_sorted_ids, all_rows.map(&:first)
  ensure
    @adapter.singleton_class.remove_method(:query_chunk_size) if @adapter.singleton_class.method_defined?(:query_chunk_size, false)
    @adapter.singleton_class.remove_method(:pluck_in_chunks) if @adapter.singleton_class.method_defined?(:pluck_in_chunks, false)
  end

  test "flush locks all documents before consolidating term and index stat deltas once (F11)" do
    @adapter.add(@index, document("1", { title: "Ruby", content: "Old" }))
    events = []
    ruby_term_id = ActiveSearchActiveRecord::Models::Term.find_by!(term: "ruby").id

    original_lock = @adapter.method(:lock_document_rows)
    original_term_deltas = @adapter.method(:apply_term_id_deltas)
    original_stat_deltas = @adapter.method(:apply_stat_deltas)

    @adapter.define_singleton_method(:lock_document_rows) do |*args, **kwargs|
      events << :lock_docs
      original_lock.call(*args, **kwargs)
    end
    @adapter.define_singleton_method(:apply_term_id_deltas) do |deltas|
      events << [ :term_deltas, deltas.dup ]
      original_term_deltas.call(deltas)
    end
    @adapter.define_singleton_method(:apply_stat_deltas) do |*args|
      events << :stat_deltas
      original_stat_deltas.call(*args)
    end

    @adapter.flush_batch(@index, [
      [ :remove, [ "1", nil ] ],
      [ :add, [ document("2", { title: "Ruby", content: "New" }), nil ] ]
    ])

    assert_equal :lock_docs, events.first
    assert_equal 1, events.count(:lock_docs)
    term_events = events.select { |e| e.is_a?(Array) && e.first == :term_deltas }
    assert_equal 1, term_events.length
    refute_includes term_events.first.last.keys, ruby_term_id, "Shared net-zero term delta should be canceled out"
    assert_equal 1, events.count(:stat_deltas)

    assert_equal 1, ActiveSearchActiveRecord::Models::Term.find_by!(term: "ruby").document_frequency
    assert_equal 0, ActiveSearchActiveRecord::Models::Term.find_by!(term: "old").document_frequency
    assert_equal 1, ActiveSearchActiveRecord::Models::Term.find_by!(term: "new").document_frequency
    assert_equal 1, ActiveSearchActiveRecord::Models::IndexStat.find_by!(
      index_name: @index.index_name.to_s,
      field: ActiveSearchActiveRecord::Adapter::DOCUMENT_COUNT_FIELD
    ).document_count
  ensure
    %i[lock_document_rows apply_term_id_deltas apply_stat_deltas].each do |m|
      @adapter.singleton_class.remove_method(m) if @adapter.singleton_class.method_defined?(m, false)
    end
  end
end
