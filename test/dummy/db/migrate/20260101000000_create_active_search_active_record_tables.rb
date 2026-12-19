class CreateActiveSearchActiveRecordTables < ActiveRecord::Migration[8.1]
  def change
    create_table :active_search_ar_documents do |t|
      t.string :index_name, null: false
      t.string :document_id, null: false
      t.text :fields_json
      t.text :field_lengths_json
      t.timestamps
    end
    add_index :active_search_ar_documents, [ :index_name, :document_id ], unique: true,
      name: "idx_active_search_ar_documents_index_document"

    create_table :active_search_ar_terms do |t|
      t.string :index_name, null: false
      term_options = { null: false }
      term_options[:collation] = "utf8mb4_bin" if connection.adapter_name.match?(/mysql/i)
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
      t.text :positions_json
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
      t.float :float_value
      t.boolean :boolean_value
      t.date :date_value
      t.datetime :datetime_value
    end
    add_index :active_search_ar_field_values, [ :field, :string_value, :document_row_id ],
      name: "idx_active_search_ar_values_string"
    add_index :active_search_ar_field_values, [ :field, :integer_value, :document_row_id ],
      name: "idx_active_search_ar_values_integer"
    add_index :active_search_ar_field_values, [ :field, :float_value, :document_row_id ],
      name: "idx_active_search_ar_values_float"
    add_index :active_search_ar_field_values, [ :field, :boolean_value, :document_row_id ],
      name: "idx_active_search_ar_values_boolean"
    add_index :active_search_ar_field_values, [ :field, :date_value, :document_row_id ],
      name: "idx_active_search_ar_values_date"
    add_index :active_search_ar_field_values, [ :field, :datetime_value, :document_row_id ],
      name: "idx_active_search_ar_values_datetime"
  end
end
