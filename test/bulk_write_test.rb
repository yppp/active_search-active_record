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
end
