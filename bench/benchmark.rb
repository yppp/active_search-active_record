#!/usr/bin/env ruby
# frozen_string_literal: true

require "fileutils"
require "json"

$LOAD_PATH.unshift File.expand_path("../lib", __dir__)

require "active_record"
require "active_support"
require "rails"
require "active_search"
require "active_search_active_record"

DOCUMENT_COUNT = Integer(ENV.fetch("DOCUMENT_COUNT", 10_000))
QUERY_RUNS = Integer(ENV.fetch("QUERY_RUNS", 20))
SEED = Integer(ENV.fetch("SEED", 20_260_718))
DATABASE_PATH = File.expand_path(ENV.fetch("BENCH_DATABASE", "tmp/benchmark.sqlite3"))

ENGLISH_TERMS = 2_000
JAPANESE_TERMS = 1_000
ENGLISH_ROOT = %w[ruby rails search database index query adapter prototype active record
  postgres mysql sqlite transaction posting field relevance tokenizer].freeze
JAPANESE_ROOT = %w[全文検索 実装 試験 速度 記録 索引 文書 検索 語句 解析 単語 文字 候補].freeze

ENGLISH_VOCABULARY = (ENGLISH_ROOT + Array.new(ENGLISH_TERMS - ENGLISH_ROOT.length) { |number|
  "english_term_#{number.to_s.rjust(4, '0')}"
}).freeze
JAPANESE_VOCABULARY = (JAPANESE_ROOT + Array.new(JAPANESE_TERMS - JAPANESE_ROOT.length) { |number|
  "日本語語#{number.to_s.rjust(4, '0')}"
}).freeze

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

def percentile(values, fraction)
  sorted = values.sort
  sorted[((sorted.length - 1) * fraction).ceil]
end

def context(query, **options)
  ActiveSearch::QueryContext.new(query: query, **options)
end

def zipf_pick(vocabulary, random)
  rank = (Math.log(1.0 - random.rand) / Math.log(0.97)).abs.floor
  vocabulary[[ rank, vocabulary.length - 1 ].min]
end

def mixed_pick(vocabulary, random)
  rank = (Math.log(1.0 - random.rand) / Math.log(0.97)).abs.floor
  vocabulary[[ rank, vocabulary.length - 1 ].min]
end

def mixed_pick_with_tail(vocabulary, random)
  if random.rand < 0.70
    mixed_pick(vocabulary, random)
  else
    vocabulary[random.rand(vocabulary.length)]
  end
end

def japanese_pick(vocabulary, random)
  if random.rand < 0.95
    mixed_pick(vocabulary, random)
  else
    vocabulary[random.rand(vocabulary.length)]
  end
end

def progress(message)
  $stdout.write("[#{Time.now.strftime('%H:%M:%S')}] #{message}\n")
  $stdout.flush
end

FileUtils.mkdir_p(File.dirname(DATABASE_PATH))
FileUtils.rm_f(DATABASE_PATH)
ActiveRecord::Base.establish_connection(adapter: "sqlite3", database: DATABASE_PATH)
ActiveRecord::Base.logger = nil
schema

ActiveSearch.configuration.apply_store_config(adapter: :active_record)
ActiveSearchActiveRecord.register!

index = ActiveSearch.define_index(:benchmark_articles) do
  text :title
  text :content
  integer :account_id
  string :status
  float :price
  boolean :featured
end
adapter = ActiveSearchActiveRecord::Adapter.new
random = Random.new(SEED)

progress("generating #{DOCUMENT_COUNT} documents")
documents = DOCUMENT_COUNT.times.map do |number|
  english = Array.new(random.rand(8..24)) { mixed_pick_with_tail(ENGLISH_VOCABULARY, random) }
  japanese = Array.new(random.rand(3..12)) { japanese_pick(JAPANESE_VOCABULARY, random) }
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

progress("indexing #{DOCUMENT_COUNT} documents")
index_started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
adapter.flush_batch(index, documents.each_slice(500).flat_map { |slice|
  slice.map { |document| [ :add, [ document, nil ] ] }
})
index_seconds = Process.clock_gettime(Process::CLOCK_MONOTONIC) - index_started
progress("indexing done: #{index_seconds.round(3)}s (#{(DOCUMENT_COUNT / index_seconds).round(1)} docs/sec)")
ActiveRecord::Base.connection.execute("VACUUM")

conditions = ActiveSearch::Conditions.new([
  ActiveSearch::Conditions::Condition.new(field: :account_id, value: 1..50)
])

queries = {
  "Japanese term" => context("日本語語0042"),
  "English term" => context("english_term_0042"),
  "Phrase" => context('"english_term_0042 english_term_0043"'),
  "Text + filter" => context("english_term_0042", conditions: conditions),
  "Filter only" => context(nil, conditions: conditions),
  "Worst case (legacy high-frequency)" => context("検索")
}

latencies = queries.transform_values do |query_context|
  adapter.search(index, query_context)
  values = Array.new(QUERY_RUNS) do
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    response = adapter.search(index, query_context)
    elapsed = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000
    progress("#{query_context.query.inspect} returned #{response[:total]} in #{elapsed.round(1)}ms")
    elapsed
  end
  values
end

row_counts = {
  documents: ActiveSearchActiveRecord::Models::Document.count,
  terms: ActiveSearchActiveRecord::Models::Term.count,
  postings: ActiveSearchActiveRecord::Models::Posting.count,
  field_values: ActiveSearchActiveRecord::Models::FieldValue.count
}

result = {
  prototype: true,
  ruby: RUBY_VERSION,
  rails: Rails.version,
  database: "SQLite #{ActiveRecord::Base.connection.database_version}",
  seed: SEED,
  document_count: DOCUMENT_COUNT,
  query_runs: QUERY_RUNS,
  vocabulary: {
    english_terms: ENGLISH_VOCABULARY.length,
    japanese_terms: JAPANESE_VOCABULARY.length,
    distribution: "Zipf-like"
  },
  indexing: {
    seconds: index_seconds.round(3),
    docs_per_second: (DOCUMENT_COUNT / index_seconds).round(1)
  },
  row_counts: row_counts,
  sqlite_file_bytes: File.size(DATABASE_PATH),
  query_latency_ms: latencies.to_h { |name, values|
    [ name, { p50: percentile(values, 0.50).round(3), p95: percentile(values, 0.95).round(3) } ]
  }
}

puts JSON.pretty_generate(result)
