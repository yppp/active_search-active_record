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
    assert_equal 0.0, search("Ruby", limit: 0)[:results].length
    assert_equal 5, search("Ruby", limit: 0)[:total]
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
    ActiveRecord::Base.connection.create_table :active_search_ar_documents do |t|
      t.string :index_name, null: false
      t.string :document_id, null: false
      t.text :fields_json
      t.text :field_lengths_json
      t.timestamps
    end
    ActiveRecord::Base.connection.add_index :active_search_ar_documents, [ :index_name, :document_id ], unique: true
  end
end
