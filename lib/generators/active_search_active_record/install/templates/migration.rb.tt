class CreateActiveSearchActiveRecordTables < ActiveRecord::Migration[8.1]
  def change
    mysql = connection.adapter_name.match?(/mysql/i)
    text_options = mysql ? { limit: 16_777_215 } : {}
    float_options = mysql ? { limit: 53 } : {}

    create_table :active_search_ar_documents do |t|
      t.string :index_name, null: false
      document_id_options = { null: false }
      document_id_options[:collation] = "utf8mb4_bin" if mysql
      t.string :document_id, **document_id_options
      t.text :fields_json, **text_options
      t.text :field_lengths_json, **text_options
      t.timestamps
    end
    add_index :active_search_ar_documents, [ :index_name, :document_id ], unique: true,
      name: "idx_active_search_ar_documents_index_document"

    create_table :active_search_ar_terms do |t|
      t.string :index_name, null: false
      term_options = { null: false }
      term_options[:collation] = "utf8mb4_bin" if mysql
      t.string :term, **term_options
      t.integer :document_frequency, null: false, default: 0
    end
    add_index :active_search_ar_terms, [ :index_name, :term ], unique: true,
      name: "idx_active_search_ar_terms_index_term"

    create_table :active_search_ar_postings do |t|
      t.bigint :term_id, null: false
      t.bigint :document_row_id, null: false
      t.string :field, null: false
      t.integer :term_frequency, null: false
      t.text :positions_json, **text_options
    end
    add_index :active_search_ar_postings, [ :term_id, :document_row_id, :field ], unique: true,
      name: "idx_active_search_ar_postings_term_document_field"
    add_index :active_search_ar_postings, :document_row_id,
      name: "idx_active_search_ar_postings_document"

    create_table :active_search_ar_field_values do |t|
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

    create_table :active_search_ar_index_stats do |t|
      t.string :index_name, null: false
      t.string :field, null: false
      t.bigint :document_count, null: false, default: 0
      t.bigint :length_sum, null: false, default: 0
    end
    add_index :active_search_ar_index_stats, [ :index_name, :field ], unique: true,
      name: "idx_active_search_ar_index_stats_index_field"
  end
end
