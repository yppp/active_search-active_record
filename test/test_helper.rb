require "active_record"
require "active_support"
require "active_support/core_ext/numeric/time"
require "rails"
require "minitest/autorun"
require "active_search"
require "active_search_active_record"

ENV["RAILS_ENV"] = "test"

ActiveSearch.configuration.apply_store_config(adapter: :active_record)
ActiveSearchActiveRecord.register!

def asar_test_database_config
  db = ENV["ASAR_TEST_DB"]&.strip&.downcase
  url = ENV["DATABASE_URL"]&.strip
  url = ENV["ASAR_TEST_DATABASE_URL"]&.strip if url.nil? || url.empty?

  case db
  when "sqlite", "sqlite3"
    { adapter: "sqlite3", database: ":memory:" }
  when nil, ""
    url && !url.empty? ? url : { adapter: "sqlite3", database: ":memory:" }
  when "postgres", "postgresql", "pg"
    if url && !url.empty?
      url
    else
      raise "ASAR_TEST_DB=#{db} requires DATABASE_URL or ASAR_TEST_DATABASE_URL"
    end
  when "mysql", "mysql2"
    if url && !url.empty?
      url
    else
      raise "ASAR_TEST_DB=#{db} requires DATABASE_URL or ASAR_TEST_DATABASE_URL"
    end
  else
    raise ArgumentError, "Unsupported ASAR_TEST_DB=#{db.inspect}. Expected sqlite3, postgresql, or mysql2."
  end
end

def create_asar_documents_table!(conn = ActiveRecord::Base.connection, force: false)
  mysql = conn.adapter_name.match?(/mysql/i)
  text_options = mysql ? { limit: 16_777_215 } : {}
  document_id_options = { null: false }
  document_id_options[:collation] = "utf8mb4_bin" if mysql

  conn.create_table :active_search_ar_documents, force: force do |t|
    t.string :index_name, null: false
    t.string :document_id, **document_id_options
    t.text :fields_json, **text_options
    t.text :field_lengths_json, **text_options
    t.timestamps
  end
  conn.add_index :active_search_ar_documents, [ :index_name, :document_id ], unique: true
end

def define_asar_test_schema!
  ActiveRecord::Schema.define do
    mysql = connection.adapter_name.match?(/mysql/i)
    text_options = mysql ? { limit: 16_777_215 } : {}
    float_options = mysql ? { limit: 53 } : {}

    create_asar_documents_table!(connection, force: true)

    create_table :active_search_ar_terms, force: true do |t|
      t.string :index_name, null: false
      term_options = { null: false }
      term_options[:collation] = "utf8mb4_bin" if mysql
      t.string :term, **term_options
      t.integer :document_frequency, null: false, default: 0
    end
    add_index :active_search_ar_terms, [ :index_name, :term ], unique: true

    create_table :active_search_ar_postings, force: true do |t|
      t.bigint :term_id, null: false
      t.bigint :document_row_id, null: false
      t.string :field, null: false
      t.integer :term_frequency, null: false
      t.text :positions_json, **text_options
    end
    add_index :active_search_ar_postings, [ :term_id, :document_row_id, :field ], unique: true
    add_index :active_search_ar_postings, :document_row_id

    create_table :active_search_ar_field_values, force: true do |t|
      t.bigint :document_row_id, null: false
      t.string :field, null: false
      t.string :value_type, null: false
      t.string :string_value
      t.bigint :integer_value
      t.float :float_value, **float_options
      t.boolean :boolean_value
      t.date :date_value
      t.datetime :datetime_value
    end
    add_index :active_search_ar_field_values, [ :document_row_id, :field ],
      name: "idx_active_search_ar_values_document_field"

    create_table :active_search_ar_index_stats, force: true do |t|
      t.string :index_name, null: false
      t.string :field, null: false
      t.bigint :document_count, null: false, default: 0
      t.bigint :length_sum, null: false, default: 0
    end
    add_index :active_search_ar_index_stats, [ :index_name, :field ], unique: true,
      name: "idx_active_search_ar_index_stats_index_field"
  end
end

ActiveRecord::Base.establish_connection(asar_test_database_config)
ActiveRecord::Base.logger = nil
define_asar_test_schema!

class ActiveSearchActiveRecordTest < ActiveSupport::TestCase
  make_my_diffs_pretty!

  def setup
    ActiveSearchActiveRecord::Models::Posting.delete_all
    ActiveSearchActiveRecord::Models::FieldValue.delete_all
    ActiveSearchActiveRecord::Models::Document.delete_all
    ActiveSearchActiveRecord::Models::Term.delete_all
    ActiveSearchActiveRecord::Models::IndexStat.delete_all
  end

  def define_index(name = :articles, &block)
    ActiveSearch.configuration.unregister_index(name)
    ActiveSearch.define_index(name, &block)
  end

  def document(id:, data:, definition:, index_name: "articles")
    ActiveSearch::Document.new(id: id, data: data, definition: definition)
  end
end
