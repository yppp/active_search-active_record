#!/usr/bin/env ruby
# frozen_string_literal: true

require "fileutils"
require "json"
require "stackprof"

$LOAD_PATH.unshift File.expand_path("../lib", __dir__)

require "active_record"
require "active_support"
require "rails"
require "active_search"
require "active_search_active_record"

DOCUMENT_COUNT = Integer(ENV.fetch("DOCUMENT_COUNT", 1_000))
QUERY_RUNS = Integer(ENV.fetch("QUERY_RUNS", 3))
SEED = Integer(ENV.fetch("SEED", 20_260_718))
DATABASE_PATH = File.expand_path(ENV.fetch("BENCH_DATABASE", "tmp/profile.sqlite3"))
PROFILE_PATH = File.expand_path(ENV.fetch("PROFILE_PATH", "tmp/profile.dump"))

ENGLISH_WORDS = %w[
  ruby rails search database index query adapter prototype active record
  postgres mysql sqlite transaction posting field relevance tokenizer
].freeze
JAPANESE_WORDS = %w[
  全文検索 実装 試験 速度 記録 索引 文書 検索 語句 解析 単語 文字 候補
].freeze

def schema
  ActiveRecord::Schema.define do
    create_table :active_search_ar_documents do |t|
      t.string :index_name, null: false
      t.string :document_id, null: false
      t.text :fields_json
      t.text :field_lengths_json
      t.timestamps
    end
    add_index :active_search_ar_documents, [ :index_name, :document_id ], unique: true

    create_table :active_search_ar_terms do |t|
      t.string :index_name, null: false
      t.string :term, null: false
      t.integer :document_frequency, null: false, default: 0
    end
    add_index :active_search_ar_terms, [ :index_name, :term ], unique: true

    create_table :active_search_ar_postings do |t|
      t.bigint :term_id, null: false
      t.bigint :document_row_id, null: false
      t.string :field, null: false
      t.integer :term_frequency, null: false
      t.text :positions_json
    end
    add_index :active_search_ar_postings, [ :term_id, :document_row_id, :field ], unique: true
    add_index :active_search_ar_postings, :document_row_id

    create_table :active_search_ar_field_values do |t|
      t.bigint :document_row_id, null: false
      t.string :field, null: false
      t.string :value_type, null: false
      t.string :string_value
      t.bigint :integer_value
      t.float :float_value
      t.boolean :boolean_value
      t.date :date_value
      t.datetime :datetime_value
    end
    add_index :active_search_ar_field_values, [ :field, :string_value, :document_row_id ]
    add_index :active_search_ar_field_values, [ :field, :integer_value, :document_row_id ]
    add_index :active_search_ar_field_values, [ :field, :float_value, :document_row_id ]
    add_index :active_search_ar_field_values, [ :field, :boolean_value, :document_row_id ]
    add_index :active_search_ar_field_values, [ :field, :date_value, :document_row_id ]
    add_index :active_search_ar_field_values, [ :field, :datetime_value, :document_row_id ]
  end
end

FileUtils.mkdir_p(File.dirname(DATABASE_PATH))
FileUtils.rm_f(DATABASE_PATH)
ActiveRecord::Base.establish_connection(adapter: "sqlite3", database: DATABASE_PATH)
ActiveRecord::Base.logger = nil
schema

ActiveSearch.configuration.apply_store_config(adapter: :active_record)
ActiveSearchActiveRecord.register!

index = ActiveSearch.define_index(:profile_articles) do
  text :title
  text :content
  integer :account_id
  string :status
  float :price
  boolean :featured
end
adapter = ActiveSearchActiveRecord::Adapter.new
random = Random.new(SEED)

documents = DOCUMENT_COUNT.times.map do |number|
  english = Array.new(random.rand(8..24)) { ENGLISH_WORDS.sample(random: random) }
  japanese = Array.new(random.rand(3..12)) { JAPANESE_WORDS.sample(random: random) }
  ActiveSearch::Document.new(
    id: number.to_s,
    data: {
      title: ( [ japanese.first ] + english.first(3) ).join(" "),
      content: ( english + japanese ).join(" "),
      account_id: random.rand(1..100),
      status: random.rand(2).zero? ? "published" : "draft",
      price: random.rand * 100,
      featured: random.rand(2).zero?
    },
    definition: index.definition
  )
end

write_profile = File.expand_path(ENV.fetch("WRITE_PROFILE", "tmp/write.dump"))
query_profile = File.expand_path(ENV.fetch("QUERY_PROFILE", "tmp/query.dump"))
FileUtils.mkdir_p(File.dirname(write_profile))
FileUtils.mkdir_p(File.dirname(query_profile))

index_started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
StackProf.run(mode: :wall, interval: 1_000, raw: true, out: write_profile) do
  adapter.flush_batch(index, documents.each_slice(500).flat_map { |slice|
    slice.map { |document| [ :add, [ document, nil ] ] }
  })
end
index_seconds = Process.clock_gettime(Process::CLOCK_MONOTONIC) - index_started

conditions = ActiveSearch::Conditions.new([
  ActiveSearch::Conditions::Condition.new(field: :account_id, value: 1..50)
])
queries = {
  "Japanese term" => ActiveSearch::QueryContext.new(query: "検索"),
  "English term" => ActiveSearch::QueryContext.new(query: "ruby"),
  "Phrase" => ActiveSearch::QueryContext.new(query: '"ruby search"'),
  "Text + filter" => ActiveSearch::QueryContext.new(query: "ruby", conditions: conditions),
  "Filter only" => ActiveSearch::QueryContext.new(query: nil, conditions: conditions)
}

query_started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
StackProf.run(mode: :wall, interval: 1_000, raw: true, out: query_profile) do
  queries.each do |name, query_context|
    adapter.search(index, query_context)
    QUERY_RUNS.times { adapter.search(index, query_context) }
  end
end
query_seconds = Process.clock_gettime(Process::CLOCK_MONOTONIC) - query_started

puts JSON.pretty_generate(
  document_count: DOCUMENT_COUNT,
  query_runs: QUERY_RUNS,
  indexing_seconds: index_seconds.round(3),
  indexing_docs_per_second: (DOCUMENT_COUNT / index_seconds).round(1),
  query_seconds: query_seconds.round(3),
  write_profile: write_profile,
  query_profile: query_profile
)
