require "json"
require "set"
require "date"
require "time"
require "active_support/core_ext/hash/keys"
require "active_support/core_ext/object/blank"

require_relative "adapter/writing"
require_relative "adapter/query_building"
require_relative "adapter/scoring"
require_relative "adapter/highlighting"

module ActiveSearchActiveRecord
  class Adapter < ActiveSearch::StoreAdapters::Base
    include Writing
    include QueryBuilding
    include Scoring
    include Highlighting

    QueryPlan = Data.define(:index_name, :query, :fields, :operator, :clauses, :conditions,
      :sort, :limit, :offset, :highlight_opts, :hit_fields, :definition)

    TABLE_NAMES = %w[
      active_search_ar_documents
      active_search_ar_terms
      active_search_ar_postings
      active_search_ar_field_values
      active_search_ar_index_stats
    ].freeze
    DOCUMENT_COUNT_FIELD = ""

    INSERT_CHUNK_SIZE = 500
    QUERY_CHUNK_SIZE = 400
    DELTA_CHUNK_SIZE = 100
    MAX_WRITE_RETRIES = 3
    SQLITE_BUSY_RETRY_BUDGET = 2.0
    SQLITE_BUSY_INITIAL_BACKOFF = 0.01
    SQLITE_BUSY_MAX_BACKOFF = 0.25
    MISSING_TABLES_PREFIX = "Active Search Active Record tables are missing:"
    CLIENT_ERRORS = [
      ::ActiveRecord::StatementInvalid,
      ::ActiveRecord::ConnectionNotEstablished
    ].freeze
    CONCURRENCY_ERRORS = [
      ActiveRecord::RecordNotUnique,
      ActiveRecord::Deadlocked
    ].freeze

    def ping
      connection = Models::Base.connection
      model_table_names.all? { |table| connection.data_source_exists?(table) }
    rescue ActiveRecord::ActiveRecordError
      false
    end

    def capabilities
      @capabilities ||= ActiveSearch::Capabilities.new(
        highlighting: true,
        highlight_snippet_units: %i[ words characters ],
        highlight_per_field_markers: true,
        highlight_per_field_snippets: true,
        operator: true,
        missing_filters: true,
        index_creation: false,
        collection_ranges: true,
        max_result_window: nil
      )
    end

    def observe_index(index)
      ensure_tables_exist!

      index.definition.fields.map do |field|
        ActiveSearch::Schema::Observation.new(name: field.name, role: field.role)
      end
    end

    def missing_index?(error)
      target = error.is_a?(ActiveSearch::AdapterError) && error.cause ? error.cause : error
      target.is_a?(ActiveRecord::StatementInvalid) && target.message.start_with?(MISSING_TABLES_PREFIX)
    end

    def perform_drop(index)
      ensure_tables_exist!
      index_name = index.index_name.to_s
      with_write_retry do
        document_ids = Models::Document.where(index_name: index_name).select(:id)
        Models::Posting.where(document_row_id: document_ids).delete_all
        Models::FieldValue.where(document_row_id: document_ids).delete_all
        Models::Document.where(index_name: index_name).delete_all
        Models::Term.where(index_name: index_name).delete_all
        Models::IndexStat.where(index_name: index_name).delete_all
      end
    end

    def type_casters
      @type_casters ||= {
        integer: ActiveSearch::Type::Integer.new,
        float: ActiveSearch::Type::Float.new,
        boolean: ActiveSearch::Type::Boolean.new,
        date: ActiveSearch::Type::Date.new,
        datetime: ActiveSearch::Type::DateTime.new
      }
    end

    private

    def model_table_names
      [
        Models::Document,
        Models::Term,
        Models::Posting,
        Models::FieldValue,
        Models::IndexStat
      ].map(&:table_name)
    end

    def ensure_tables_exist!
      connection = Models::Base.connection
      missing = model_table_names.reject { |table| connection.data_source_exists?(table) }
      return if missing.empty?

      raise ActiveRecord::StatementInvalid,
        "#{MISSING_TABLES_PREFIX} #{missing.join(', ')}. " \
        "Run `rails generate active_search_active_record:install` and migrate."
    end

    def query_chunk_size
      QUERY_CHUNK_SIZE
    end

    def pluck_in_chunks(scope, column, values, *pluck_columns)
      list = values.to_a
      return [] if list.empty?

      results = []
      list.each_slice(query_chunk_size) do |slice|
        results.concat(scope.where(column => slice).pluck(*pluck_columns))
      end
      results
    end

    def delete_in_chunks(scope, column, values)
      list = values.to_a
      return if list.empty?

      list.each_slice(query_chunk_size) do |slice|
        scope.where(column => slice).delete_all
      end
    end

    def result_for(document, plan, score = nil, matched_terms_map = nil)
      selected_fields = selected_hit_fields(plan)
      deserialized = deserialize_fields(document[:fields_json]).slice(*selected_fields)
      fields = cast_fields(deserialized, plan.definition)
      {
        id: document[:document_id],
        score: score || score_for(document, plan),
        fields: fields,
        highlights: highlights_for(document, plan, matched_terms_map)
      }
    end

    def selected_hit_fields(plan)
      (plan.hit_fields || plan.definition.field_names).map(&:to_sym)
    end

    def deserialize_fields(json)
      JSON.parse(json).symbolize_keys
    end

    def cast_fields(fields, definition)
      fields.to_h do |name, value|
        field = definition[name]
        [ name, cast_field_value(value, field&.type) ]
      end
    end

    def cast_field_value(value, type)
      return value if value.nil?

      if value.is_a?(Array)
        value.map { |member| cast_field_value(member, type) }
      else
        case type
        when :date then value.is_a?(String) ? Date.iso8601(value) : value
        when :datetime then value.is_a?(String) ? Time.iso8601(value) : value
        else value
        end
      end
    end
  end
end
