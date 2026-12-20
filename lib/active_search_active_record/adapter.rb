require "json"
require "set"
require "date"
require "time"
require "active_support/core_ext/hash/keys"
require "active_support/core_ext/object/blank"

module ActiveSearchActiveRecord
  class Adapter < ActiveSearch::StoreAdapters::Base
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

    def write(index, document, routing: nil)
      ensure_tables_exist!
      index_name = index.index_name.to_s
      with_write_retry do
        replace_documents(index_name, [ document ])
      end
    end

    def delete(index, id, routing: nil)
      ensure_tables_exist!
      index_name = index.index_name.to_s
      with_write_retry { remove_documents(index_name, [ id.to_s ]) }
    end

    def flush(index, operations, **options)
      return if operations.empty?

      ensure_tables_exist!
      index_name = index.index_name.to_s
      with_write_retry do
        final_documents = {}
        removed_ids = Set.new

        operations.each do |operation, args|
          case operation
          when :add
            document, = args
            final_documents[document.id.to_s] = document
            removed_ids.delete(document.id.to_s)
          when :remove
            id, = args
            final_documents.delete(id.to_s)
            removed_ids << id.to_s
          end
        end

        remove_documents(index_name, removed_ids.to_a)
        replace_documents(index_name, final_documents.values)
      end
    end

    def with_write_retry(max_retries: MAX_WRITE_RETRIES, busy_budget: SQLITE_BUSY_RETRY_BUDGET)
      concurrency_attempts = 0
      backoff = SQLITE_BUSY_INITIAL_BACKOFF
      started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      begin
        Models::Document.transaction(requires_new: true) do
          yield
        end
      rescue ActiveRecord::ActiveRecordError => error
        if sqlite_busy_error?(error)
          remaining = busy_budget - (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at)
          raise if remaining <= 0

          sleep([ backoff, remaining ].min)
          backoff = [ backoff * 2, SQLITE_BUSY_MAX_BACKOFF ].min
          retry
        end

        raise unless retryable_concurrency_error?(error)

        concurrency_attempts += 1
        raise if concurrency_attempts > max_retries

        retry
      end
    end

    def retryable_concurrency_error?(error)
      CONCURRENCY_ERRORS.any? { |klass| error.is_a?(klass) }
    end

    def sqlite_busy_error?(error)
      error.is_a?(ActiveRecord::StatementTimeout) &&
        error.cause&.class&.name == "SQLite3::BusyException"
    end

    def replace_documents(index_name, documents)
      return if documents.empty?

      now = Time.current
      entries = documents.map do |document|
        lengths = field_lengths(document)
        payload = document_payload(index_name, document, lengths: lengths, now: now)
        [ payload, lengths ]
      end.sort_by { |payload, _lengths| [ payload[:index_name], payload[:document_id] ] }

      payloads = entries.map(&:first)
      new_lengths_by_id = entries.to_h { |payload, lengths| [ payload[:document_id], lengths ] }
      doc_ids = payloads.map { |payload| payload[:document_id] }

      # Insert stubs for new document_ids with field_lengths_json: nil so existing rows
      # stay untouched and we can lock every target row before reading prior stats.
      insert_document_stubs(payloads, now: now)
      locked_rows = pluck_in_chunks(
        Models::Document.where(index_name: index_name).order(:id).lock,
        :document_id, doc_ids, :id, :document_id, :field_lengths_json
      )
      row_ids = {}
      stat_doc_deltas = Hash.new(0)
      stat_length_deltas = Hash.new(0)
      locked_rows.each do |id, document_id, old_lengths_json|
        row_ids[document_id] = id
        if old_lengths_json.nil?
          stat_doc_deltas[DOCUMENT_COUNT_FIELD] += 1
        else
          JSON.parse(old_lengths_json).each do |field, length|
            field_name = field.to_s
            stat_doc_deltas[field_name] -= 1
            stat_length_deltas[field_name] -= length.to_i
          end
        end
      end
      locked_ids = row_ids.values

      upsert_documents(payloads)

      deltas = Hash.new(0)
      old_pairs = pluck_in_chunks(Models::Posting.distinct, :document_row_id, locked_ids, :term_id, :document_row_id)
      old_pairs.each { |term_id, _document_row_id| deltas[term_id] -= 1 }

      delete_in_chunks(Models::Posting, :document_row_id, locked_ids)
      delete_in_chunks(Models::FieldValue, :document_row_id, locked_ids)

      posting_rows = []
      field_value_rows = []
      new_terms = Set.new
      new_doc_terms = Set.new

      documents.each do |document|
        doc_id = document.id.to_s
        row_id = row_ids.fetch(doc_id)
        new_lengths_by_id.fetch(doc_id).each do |field_name, length|
          stat_doc_deltas[field_name] += 1
          stat_length_deltas[field_name] += length.to_i
        end
        document.search_fields.each do |field|
          value = document.data[field]
          next unless value.is_a?(String)

          tokens = Tokenizer.tokenize(value)
          tokens.group_by(&:term).each do |term_text, postings|
            new_terms << term_text
            new_doc_terms << [ term_text, row_id ]
            posting_rows << {
              term_text: term_text,
              document_row_id: row_id,
              field: field.to_s,
              term_frequency: postings.length,
              positions_json: JSON.generate(postings.map(&:position).uniq.sort)
            }
          end
        end
        field_value_rows.concat(field_values_for(row_id, document))
      end

      ensure_terms(index_name, new_terms)
      term_ids = term_ids_for(index_name, new_terms)
      posting_rows.each { |row| row[:term_id] = term_ids.fetch(row[:term_text]) }
      insert_rows(Models::Posting, posting_rows.map { |row| row.except(:term_text) })
      insert_rows(Models::FieldValue, field_value_rows)

      new_doc_terms.each { |term_text, _row_id| deltas[term_ids.fetch(term_text)] += 1 }
      deltas.delete_if { |_term_id, delta| delta.zero? }
      apply_term_id_deltas(deltas)
      apply_stat_deltas(index_name, stat_doc_deltas, stat_length_deltas)
    end

    def remove_documents(index_name, document_ids)
      ids = document_ids.map(&:to_s).uniq.sort
      return if ids.empty?

      rows = pluck_in_chunks(
        Models::Document.where(index_name: index_name).order(:id).lock,
        :document_id, ids, :id, :document_id, :field_lengths_json
      )
      return if rows.empty?

      row_ids = rows.map(&:first)
      stat_doc_deltas = Hash.new(0)
      stat_length_deltas = Hash.new(0)
      rows.each do |_id, _document_id, old_lengths_json|
        next if old_lengths_json.nil?

        stat_doc_deltas[DOCUMENT_COUNT_FIELD] -= 1
        JSON.parse(old_lengths_json).each do |field, length|
          field_name = field.to_s
          stat_doc_deltas[field_name] -= 1
          stat_length_deltas[field_name] -= length.to_i
        end
      end

      deltas = Hash.new(0)
      old_pairs = pluck_in_chunks(Models::Posting.distinct, :document_row_id, row_ids, :term_id, :document_row_id)
      old_pairs.each { |term_id, _document_row_id| deltas[term_id] -= 1 }

      delete_in_chunks(Models::Posting, :document_row_id, row_ids)
      delete_in_chunks(Models::FieldValue, :document_row_id, row_ids)
      delete_in_chunks(Models::Document, :id, row_ids)

      deltas.delete_if { |_term_id, delta| delta.zero? }
      apply_term_id_deltas(deltas)
      apply_stat_deltas(index_name, stat_doc_deltas, stat_length_deltas)
    end

    def document_payload(index_name, document, lengths: nil, now: Time.current)
      lengths ||= field_lengths(document)
      {
        index_name: index_name,
        document_id: document.id.to_s,
        fields_json: JSON.generate(serializable_fields(document.data)),
        field_lengths_json: JSON.generate(lengths),
        created_at: now,
        updated_at: now
      }
    end

    def insert_document_stubs(payloads, now: Time.current)
      stubs = payloads.map do |payload|
        {
          index_name: payload[:index_name],
          document_id: payload[:document_id],
          fields_json: "{}",
          field_lengths_json: nil,
          created_at: now,
          updated_at: now
        }
      end
      options = { record_timestamps: false }
      if Models::Base.connection.supports_insert_conflict_target?
        options[:unique_by] = %i[index_name document_id]
      end
      stubs.each_slice(INSERT_CHUNK_SIZE) do |slice|
        Models::Document.insert_all(slice, **options)
      end
    end

    def upsert_documents(rows)
      options = {
        update_only: %i[fields_json field_lengths_json updated_at],
        record_timestamps: false
      }
      if Models::Base.connection.supports_insert_conflict_target?
        options[:unique_by] = %i[index_name document_id]
      end
      rows.each_slice(INSERT_CHUNK_SIZE) do |slice|
        Models::Document.upsert_all(slice, **options)
      end
    end

    def ensure_terms(index_name, terms)
      sorted_terms = terms.to_a.uniq.sort
      return if sorted_terms.empty?

      rows = sorted_terms.map do |term|
        { index_name: index_name, term: term, document_frequency: 0 }
      end

      options = {}
      if Models::Base.connection.supports_insert_conflict_target?
        options[:unique_by] = %i[index_name term]
      end
      rows.each_slice(INSERT_CHUNK_SIZE) do |slice|
        Models::Term.insert_all(slice, **options)
      end
    end

    def term_ids_for(index_name, terms)
      term_list = terms.to_a.uniq
      return {} if term_list.empty?

      resolved = pluck_in_chunks(
        Models::Term.where(index_name: index_name),
        :term, term_list, :term, :id
      ).to_h
      missing = (term_list - resolved.keys).sort
      if missing.any?
        # Re-read with a locking read so REPEATABLE READ snapshots (e.g. MySQL)
        # observe term rows committed concurrently by another writer.
        resolved.merge!(
          pluck_in_chunks(
            Models::Term.where(index_name: index_name).order(:id).lock,
            :term, missing, :term, :id
          ).to_h
        )
      end
      resolved
    end

    def insert_rows(model, rows, options = {})
      rows.each_slice(INSERT_CHUNK_SIZE) do |slice|
        model.insert_all!(slice, **options)
      end
    end

    def apply_term_id_deltas(deltas)
      return if deltas.empty?

      deltas.sort_by(&:first).each_slice(DELTA_CHUNK_SIZE) do |slice|
        cases = slice.map do |term_id, delta|
          delta = delta.to_i
          expression = delta >= 0 ? "document_frequency + #{delta}" : "document_frequency - #{delta.abs}"
          "WHEN #{term_id.to_i} THEN #{expression}"
        end.join(" ")
        ids = slice.map(&:first)
        Models::Term.where(id: ids).update_all(
          "document_frequency = CASE id #{cases} ELSE document_frequency END"
        )
      end
    end

    def apply_stat_deltas(index_name, doc_deltas, length_deltas)
      fields = (doc_deltas.keys + length_deltas.keys).uniq.reject do |field|
        doc_deltas[field].zero? && length_deltas[field].zero?
      end.sort
      return if fields.empty?

      ensure_stat_rows(index_name, fields)
      connection = Models::Base.connection
      fields.each_slice(DELTA_CHUNK_SIZE) do |slice|
        doc_cases = slice.map do |field|
          delta = doc_deltas[field].to_i
          expression = delta >= 0 ? "document_count + #{delta}" : "document_count - #{delta.abs}"
          "WHEN #{connection.quote(field)} THEN #{expression}"
        end.join(" ")
        len_cases = slice.map do |field|
          delta = length_deltas[field].to_i
          expression = delta >= 0 ? "length_sum + #{delta}" : "length_sum - #{delta.abs}"
          "WHEN #{connection.quote(field)} THEN #{expression}"
        end.join(" ")
        Models::IndexStat.where(index_name: index_name, field: slice).update_all(
          "document_count = CASE field #{doc_cases} ELSE document_count END, " \
          "length_sum = CASE field #{len_cases} ELSE length_sum END"
        )
      end
    end

    def ensure_stat_rows(index_name, fields)
      rows = fields.map do |field|
        { index_name: index_name, field: field, document_count: 0, length_sum: 0 }
      end
      options = {}
      if Models::Base.connection.supports_insert_conflict_target?
        options[:unique_by] = %i[index_name field]
      end
      rows.each_slice(INSERT_CHUNK_SIZE) do |slice|
        Models::IndexStat.insert_all(slice, **options)
      end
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

    def field_values_for(row_id, document)
      rows = document.definition.fields.each_with_object([]) do |field, values|
        next if field.type == :text

        value = document.data[field.name]
        next if value.nil?

        field_values = field.multiple? ? Array(value) : [ value ]
        field_values.each do |element|
          values << {
            document_row_id: row_id,
            field: field.name.to_s,
            value_type: field.type.to_s,
            string_value: nil,
            integer_value: nil,
            float_value: nil,
            boolean_value: nil,
            date_value: nil,
            datetime_value: nil,
            **field_value_attributes(field.type, element)
          }
        end
      end
      rows
    end

    def field_value_attributes(type, value)
      case type
      when :string then { string_value: value.to_s }
      when :integer then { integer_value: value.to_i }
      when :float then { float_value: value.to_f }
      when :boolean then { boolean_value: value }
      when :date then { date_value: value.to_date }
      when :datetime then { datetime_value: value.to_time }
      else raise ArgumentError, "Unsupported filter type: #{type}"
      end
    end

    def field_lengths(document)
      document.search_fields.each_with_object({}) do |field, lengths|
        value = document.data[field]
        lengths[field.to_s] = Tokenizer.field_length(value) if value.is_a?(String)
      end
    end

    def serializable_fields(fields)
      fields.transform_values do |value|
        case value
        when DateTime, Time then value.iso8601(6)
        when Date then value.iso8601
        when Array then value.map { |item| serializable_fields({ value: item }).fetch(:value) }
        else value
        end
      end
    end

    def build_raw_query(index, query_context, routing:)
      QueryPlan.new(
        index_name: index.index_name.to_s,
        query: query_context.query,
        fields: query_context.fields || index.definition.search_fields,
        operator: query_context.operator || :and,
        clauses: QueryParser.new.parse(query_context.query),
        conditions: query_context.all_conditions,
        sort: query_context.sort,
        limit: query_context.limit,
        offset: query_context.offset,
        highlight_opts: query_context.highlight_opts,
        hit_fields: query_context.hit_fields,
        definition: index.definition
      )
    end

    def execute_query(index, raw_query, query_context, routing: nil)
      candidate_ids = candidate_ids(raw_query)
      field_values = load_field_values(candidate_ids, raw_query)
      filtered_ids = candidate_ids.select do |document_id|
        conditions_match?(document_id, raw_query.conditions, field_values)
      end
      total = filtered_ids.length

      document_rows = load_document_rows(raw_query.index_name, filtered_ids)
      scores = score_documents(document_rows, raw_query)
      sort_values = load_sort_values(filtered_ids, raw_query, field_values)

      sorted = document_rows.sort do |left, right|
        compare_documents(left, right, raw_query, scores, sort_values)
      end
      offset = raw_query.offset.to_i
      limit = raw_query.limit.respond_to?(:to_i) ? raw_query.limit.to_i : nil
      page = limit.nil? ? sorted.drop(offset) : sorted.drop(offset).first(limit)
      matched_terms_map = preload_matched_terms(page, raw_query)

      { total: total, results: page.map { |document| result_for(document, raw_query, scores[document[:id]], matched_terms_map) } }
    end

    def candidate_ids(plan)
      scope = Models::Document.where(index_name: plan.index_name)
      return scope.pluck(:id) if plan.clauses.empty?

      clause_candidates = plan.clauses.map { |clause| documents_for_clause(plan, clause) }
      ids = if plan.operator == :or
        clause_candidates.reduce(Set.new) { |set, values| set.merge(values) }
      else
        clause_candidates.reduce { |left, right| left & right } || Set.new
      end
      pluck_in_chunks(scope, :id, ids, :id)
    end

    def prefix_like_pattern(prefix)
      "#{Models::Base.sanitize_sql_like(prefix, "\\")}%"
    end

    def prefix_like_sql
      "term LIKE ? ESCAPE #{Models::Base.connection.quote("\\")}"
    end

    def documents_for_clause(plan, clause)
      term_scope = Models::Term.where(index_name: plan.index_name)
      fields = plan.fields.map(&:to_s)
      if clause.prefix
        term_ids = term_scope.where(prefix_like_sql, prefix_like_pattern(clause.terms.first)).pluck(:id)
        return Set.new if term_ids.empty?

        return pluck_in_chunks(
          Models::Posting.distinct.where(field: fields),
          :term_id, term_ids, :document_row_id
        ).to_set
      end

      required_terms = clause.terms.uniq
      return Set.new if required_terms.empty?

      term_ids = pluck_in_chunks(term_scope, :term, required_terms, :id)
      return Set.new if term_ids.length < required_terms.length

      document_ids = if required_terms.length == 1
        pluck_in_chunks(
          Models::Posting.distinct.where(field: fields),
          :term_id, term_ids, :document_row_id
        ).to_set
      elsif term_ids.length <= query_chunk_size
        Models::Posting.where(term_id: term_ids, field: fields)
          .group(:document_row_id)
          .having("COUNT(DISTINCT term_id) = ?", required_terms.length)
          .pluck(:document_row_id)
          .to_set
      else
        doc_term_counts = Hash.new(0)
        term_ids.each_slice(query_chunk_size) do |term_slice|
          Models::Posting.where(term_id: term_slice, field: fields)
            .distinct.pluck(:term_id, :document_row_id)
            .each { |_term_id, doc_id| doc_term_counts[doc_id] += 1 }
        end
        doc_term_counts.each_with_object(Set.new) do |(doc_id, count), set|
          set << doc_id if count == required_terms.length
        end
      end
      return document_ids unless clause.phrase

      filter_phrase_matches(document_ids, term_ids, plan, clause)
    end

    def filter_phrase_matches(document_ids, term_ids, plan, clause)
      return Set.new if document_ids.empty?

      fields = plan.fields.map(&:to_s)
      rows = []
      document_ids.to_a.each_slice(query_chunk_size) do |doc_slice|
        term_ids.each_slice(query_chunk_size) do |term_slice|
          rows.concat(
            Models::Posting.where(term_id: term_slice, document_row_id: doc_slice, field: fields)
              .joins(:term)
              .pluck(:document_row_id, :field, "#{Models::Term.table_name}.term", :positions_json)
          )
        end
      end

      matched = Set.new
      rows.group_by { |doc_id, field, _term, _json| [ doc_id, field ] }.each do |(doc_id, _field), postings|
        next if matched.include?(doc_id)

        positions_by_term = postings.to_h { |_doc_id, _field, term, json| [ term, JSON.parse(json).to_set ] }
        matched << doc_id if phrase_positions_match?(positions_by_term, clause)
      end
      matched
    end

    def phrase_positions_match?(positions_by_term, clause)
      terms = clause.terms
      return false if terms.empty?

      offsets = clause.positions || Array.new(terms.length) { |index| index }
      position_sets = terms.map { |term| positions_by_term[term] }
      return false if position_sets.any? { |set| set.nil? || set.empty? }

      anchor_index = position_sets.each_index.min_by { |index| position_sets[index].size }
      anchor_offset = offsets[anchor_index]

      position_sets[anchor_index].any? do |anchor_position|
        base = anchor_position - anchor_offset
        terms.each_index.all? do |index|
          position_sets[index].include?(base + offsets[index])
        end
      end
    end

    def load_document_rows(index_name, ids)
      pluck_in_chunks(
        Models::Document.where(index_name: index_name),
        :id, ids, :id, :document_id, :fields_json, :field_lengths_json
      ).map do |id, document_id, fields_json, lengths_json|
        { id: id, document_id: document_id, fields_json: fields_json, field_lengths_json: lengths_json }
      end
    end

    def load_field_values(document_ids, plan)
      fields = (condition_fields(plan.conditions) + sort_fields(plan.sort)).uniq
      values = Hash.new { |hash, key| hash[key] = {} }
      return values if document_ids.empty? || fields.empty?

      rows = pluck_in_chunks(
        Models::FieldValue.where(field: fields),
        :document_row_id, document_ids,
        :document_row_id, :field, :value_type, :string_value, :integer_value, :float_value,
        :boolean_value, :date_value, :datetime_value
      )
      rows.each do |row|
        document_id, field, value_type, string_value, integer_value, float_value,
          boolean_value, date_value, datetime_value = row
        value = case value_type
        when "string" then string_value
        when "integer" then integer_value
        when "float" then float_value
        when "boolean" then boolean_value
        when "date" then date_value
        when "datetime" then datetime_value
        end
        values[document_id][field] ||= []
        values[document_id][field] << value
      end
      values
    end

    def condition_fields(conditions)
      conditions.flat_map do |condition|
        if condition.is_a?(ActiveSearch::Conditions::Group)
          condition.branches.flat_map { |branch| condition_fields(branch) }
        else
          [ condition.field.to_s ]
        end
      end
    end

    def score_sort?(entry)
      entry.is_a?(Module) &&
        ActiveSearch.const_defined?(:Score, false) &&
        entry.equal?(ActiveSearch.const_get(:Score, false))
    end

    def sort_fields(sort)
      sort.reject { |entry| score_sort?(entry) }.map { |entry| parse_sort(entry).first.to_s }
    end

    def load_sort_values(document_ids, plan, field_values)
      return {} if document_ids.empty? || plan.sort.empty?

      plan.sort.each_with_object({}) do |entry, values|
        next if score_sort?(entry)

        field_name, = parse_sort(entry)
        values[field_name.to_s] = document_ids.to_h do |document_id|
          [ document_id, field_values[document_id][field_name.to_s]&.first ]
        end
      end
    end

    def conditions_match?(document_id, conditions, field_values)
      conditions.all? { |condition| condition_match?(document_id, condition, field_values) }
    end

    def condition_match?(document_id, condition, field_values)
      if condition.is_a?(ActiveSearch::Conditions::Group)
        value = condition.branches.any? { |branch| conditions_match?(document_id, branch, field_values) }
        return condition.negated? ? !value : value
      end

      values = field_values[document_id][condition.field.to_s]
      if condition.missing_only?
        present = values&.any? || false
        return condition.negated? ? present : !present
      end

      matched = if condition.value.is_a?(Range)
        values&.any? { |value| range_match?(value, condition.value) } || false
      else
        expected = Array(condition.value)
        values&.any? { |value| expected.any? { |candidate| value == candidate } } || false
      end
      matched = true if condition.include_missing? && (values.nil? || values.empty?)

      condition.negated? ? !matched : matched
    end

    def range_match?(value, range)
      lower = range.begin
      upper = range.end
      return false if lower && value < lower
      return false if upper && (range.exclude_end? ? value >= upper : value > upper)
      true
    end

    def compare_documents(left, right, plan, scores, sort_values)
      plan.sort.each do |sort|
        comparison = if score_sort?(sort)
          scores[right[:id]].to_f <=> scores[left[:id]].to_f
        else
          field_name, direction = parse_sort(sort)
          compare_sort_values(
            sort_values[field_name.to_s][left[:id]],
            sort_values[field_name.to_s][right[:id]],
            direction
          )
        end
        return comparison if comparison && !comparison.zero?
      end
      comparison = scores[right[:id]].to_f <=> scores[left[:id]].to_f if plan.sort.empty? && !plan.clauses.empty?
      return comparison if comparison && !comparison.zero?

      left[:id] <=> right[:id]
    end

    def compare_sort_values(left, right, direction = :asc)
      left_missing = left.nil?
      right_missing = right.nil?
      return 1 if left_missing && !right_missing
      return -1 if !left_missing && right_missing
      return 0 if left_missing && right_missing

      comparison = case left
      when Numeric, Time, DateTime, Date then left <=> right
      else left.to_s <=> right.to_s
      end
      direction.to_sym == :desc && comparison ? -comparison : comparison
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

    def score_documents(documents, plan)
      terms = query_term_texts(plan)
      return documents.to_h { |document| [ document[:id], 0.0 ] } if terms.empty?

      term_rows = pluck_in_chunks(
        Models::Term.where(index_name: plan.index_name),
        :term, terms, :id, :term, :document_frequency
      )
      if plan.clauses.any?(&:prefix)
        term_rows.concat(prefix_term_rows(plan))
        term_rows.uniq!(&:first)
      end
      return documents.to_h { |document| [ document[:id], 0.0 ] } if term_rows.empty?

      stats = index_stats(plan.index_name)
      averages = average_lengths(plan.index_name, plan.fields, stats: stats)
      count = stats[:document_count]
      document_ids = documents.map { |document| document[:id] }
      term_ids = term_rows.map(&:first)
      fields = plan.fields.map(&:to_s)
      posting_rows = []
      document_ids.each_slice(query_chunk_size) do |doc_slice|
        term_ids.each_slice(query_chunk_size) do |term_slice|
          posting_rows.concat(
            Models::Posting.where(term_id: term_slice, document_row_id: doc_slice, field: fields)
              .pluck(:term_id, :document_row_id, :field, :term_frequency)
          )
        end
      end
      postings_by_term = posting_rows.group_by(&:first).transform_values do |rows|
        rows.group_by { |row| row[1] }
      end
      lengths = documents.to_h { |document| [ document[:id], JSON.parse(document[:field_lengths_json]) ] }

      document_ids.to_h do |document_id|
        score = term_rows.sum do |term_id, _term, document_frequency|
          idf = Math.log(1 + ((count - document_frequency + 0.5) / (document_frequency + 0.5)))
          postings_by_term.fetch(term_id, {}).fetch(document_id, []).sum do |posting|
            length = lengths[document_id][posting[2]].to_i
            tf = posting[3]
            average = averages.fetch(posting[2], 1.0)
            field_weight = field_weight(plan.fields, posting[2])
            idf * ((tf * 2.2) / (tf + 1.2 * (0.25 + 0.75 * length / [ average, 1 ].max))) * field_weight
          end
        end
        [ document_id, score ]
      end
    end

    def score_for(document, plan)
      score_documents([ document ], plan).fetch(document[:id], 0.0)
    end

    def query_term_texts(plan)
      plan.clauses.flat_map(&:terms).uniq
    end

    def prefix_term_rows(plan)
      prefixes = plan.clauses.select(&:prefix).flat_map(&:terms).uniq
      return [] if prefixes.empty?

      rows = []
      prefixes.each_slice(query_chunk_size) do |prefix_slice|
        like_sql = prefix_like_sql
        condition = prefix_slice.map { like_sql }.join(" OR ")
        patterns = prefix_slice.map { |prefix| prefix_like_pattern(prefix) }
        rows.concat(
          Models::Term.where(index_name: plan.index_name)
            .where(condition, *patterns)
            .pluck(:id, :term, :document_frequency)
        )
      end
      rows.uniq(&:first)
    end

    def index_stats(index_name)
      doc_count = 0
      sums = {}
      counts = {}
      Models::IndexStat.where(index_name: index_name).pluck(:field, :document_count, :length_sum).each do |field, count, sum|
        if field == DOCUMENT_COUNT_FIELD
          doc_count = count.to_i
        else
          counts[field] = count.to_i
          sums[field] = sum.to_i
        end
      end
      { document_count: doc_count, sums: sums, counts: counts }
    end

    def average_lengths(index_name, fields, stats: nil)
      stats ||= index_stats(index_name)
      fields.to_h do |field|
        sum = stats[:sums][field.to_s].to_f
        count = stats[:counts][field.to_s].to_i
        [ field, count.zero? ? 1.0 : sum / count ]
      end
    end

    def field_weight(fields, field)
      weights = options[:field_weights] || {}
      weights[field.to_sym] || weights[field.to_s] || 1.0
    end

    def highlights_for(document, plan, matched_terms_map = nil)
      return {} unless plan.highlight_opts

      fields = ActiveSearch::Highlighting.fields_for(plan.fields.map(&:to_s), plan.highlight_opts)
      document_fields = deserialize_fields(document[:fields_json])
      matched_terms_map ||= preload_matched_terms([ document ], plan)

      fields.each_with_object({}) do |field, highlights|
        text = document_fields[field.to_sym]
        next unless text.is_a?(String)

        matched_terms = matched_terms_map[[ document[:id], field.to_s ]]
        next if matched_terms.nil? || matched_terms.empty?

        marked = mark_matches(text, matched_terms)
        field_options = plan.highlight_opts.for_field(field.to_sym)
        marked = snippet(marked, field_options) if field_options.snippet?
        fragment = ActiveSearch::Highlighting.fragment(marked, field_options)
        highlights[field.to_sym] = fragment if fragment
      end
    end

    def preload_matched_terms(documents, plan)
      return {} if !plan.highlight_opts || documents.empty?

      fields = ActiveSearch::Highlighting.fields_for(plan.fields.map(&:to_s), plan.highlight_opts).map(&:to_s)
      return {} if fields.empty?

      exact_terms = plan.clauses.reject(&:prefix).flat_map(&:terms).uniq
      term_ids = exact_terms.empty? ? [] : pluck_in_chunks(
        Models::Term.where(index_name: plan.index_name),
        :term, exact_terms, :id
      )
      if plan.clauses.any?(&:prefix)
        term_ids.concat(prefix_term_rows(plan).map(&:first))
        term_ids.uniq!
      end
      return {} if term_ids.empty?

      doc_ids = documents.map { |document| document[:id] }
      matched = Hash.new { |hash, key| hash[key] = [] }
      doc_ids.each_slice(query_chunk_size) do |doc_slice|
        term_ids.each_slice(query_chunk_size) do |term_slice|
          Models::Posting.joins(:term)
            .where(term_id: term_slice, document_row_id: doc_slice, field: fields)
            .pluck(:document_row_id, :field, "#{Models::Term.table_name}.term")
            .each do |doc_id, field, term|
              matched[[ doc_id, field ]] << term
            end
        end
      end
      matched.transform_values!(&:uniq)
      matched
    end

    def snippet(marked, field_options)
      case field_options.snippet_unit
      when :words
        word_snippet(marked, snippet_words_for(field_options))
      when :characters, :default
        character_snippet(marked, snippet_chars_for(field_options))
      else
        marked
      end
    end

    def word_snippet(marked, word_count)
      words = marked.split(/\s+/)
      return marked if words.length <= word_count

      open_marker = ActiveSearch::Highlighting::STORE_OPEN_MARKER
      center = words.index { |word| word.include?(open_marker) } || 0
      start = [ center - word_count / 2, 0 ].max
      finish = [ start + word_count, words.length ].min
      selected = balance_markers(words[start...finish].join(" "))
      selected = "#{ActiveSearch::Highlighting::SNIPPET_ELLIPSIS} #{selected}" if start.positive?
      selected = "#{selected} #{ActiveSearch::Highlighting::SNIPPET_ELLIPSIS}" if finish < words.length
      selected
    end

    def character_snippet(marked, characters)
      open_marker = ActiveSearch::Highlighting::STORE_OPEN_MARKER
      close_marker = ActiveSearch::Highlighting::STORE_CLOSE_MARKER

      plain_length = 0
      center = nil
      marked.each_char do |char|
        if char == open_marker
          center ||= plain_length
        elsif char != close_marker
          plain_length += 1
        end
      end
      return marked if plain_length <= characters

      center ||= 0
      start = [ center - characters / 2, 0 ].max
      finish = [ start + characters, plain_length ].min
      start = [ finish - characters, 0 ].max if finish - start < characters && start.positive?

      selected = +""
      position = 0
      in_mark = false
      started_mark = false

      marked.each_char do |char|
        if char == open_marker
          in_mark = true
          if position >= start && position < finish
            selected << open_marker
            started_mark = true
          end
        elsif char == close_marker
          if started_mark
            selected << close_marker
            started_mark = false
          end
          in_mark = false
        else
          if position >= start && position < finish
            if in_mark && !started_mark
              selected << open_marker
              started_mark = true
            end
            selected << char
          end
          position += 1
        end
      end
      selected << close_marker if started_mark

      selected = "#{ActiveSearch::Highlighting::SNIPPET_ELLIPSIS}#{selected}" if start.positive?
      selected = "#{selected}#{ActiveSearch::Highlighting::SNIPPET_ELLIPSIS}" if finish < plain_length
      selected
    end

    def balance_markers(text)
      open_marker = ActiveSearch::Highlighting::STORE_OPEN_MARKER
      close_marker = ActiveSearch::Highlighting::STORE_CLOSE_MARKER
      in_mark = false
      saw_open = false
      balanced = +""

      text.each_char do |char|
        if char == open_marker
          saw_open = true
          unless in_mark
            balanced << open_marker
            in_mark = true
          end
        elsif char == close_marker
          if in_mark
            balanced << close_marker
            in_mark = false
          elsif !saw_open
            balanced.prepend(open_marker)
            balanced << close_marker
            saw_open = true
          end
        else
          balanced << char
        end
      end
      balanced << close_marker if in_mark
      balanced
    end

    def mark_matches(text, terms)
      open_marker = ActiveSearch::Highlighting::STORE_OPEN_MARKER
      close_marker = ActiveSearch::Highlighting::STORE_CLOSE_MARKER
      clean = text.delete("#{open_marker}#{close_marker}")
      return clean if terms.empty?

      normalized, raw_starts, raw_ends = normalize_with_offsets(clean)
      intervals = []
      terms.each do |term|
        next if term.empty?

        escaped = Regexp.escape(term)
        if Tokenizer::CJK.match?(term)
          term_length = term.length
          normalized.scan(/(?=#{escaped})/) do
            match_start = Regexp.last_match.begin(0)
            match_end = match_start + term_length
            intervals << [ raw_starts[match_start], raw_ends[match_end - 1] ] if match_end <= raw_starts.length
          end
        else
          pattern = /(?<![\p{Latin}\p{Nd}])#{escaped}(?![\p{Latin}\p{Nd}])/
          normalized.scan(pattern) do
            match_start, match_end = Regexp.last_match.offset(0)
            intervals << [ raw_starts[match_start], raw_ends[match_end - 1] ] if match_end > match_start
          end
        end
      end
      return clean if intervals.empty?

      merged = merge_intervals(intervals)
      chars = clean.chars
      result = +""
      cursor = 0
      merged.each do |start_index, end_index|
        result << chars[cursor...start_index].join if start_index > cursor
        result << open_marker << chars[start_index...end_index].join << close_marker
        cursor = end_index
      end
      result << chars[cursor..].join if cursor < chars.length
      result
    end

    def normalize_with_offsets(text)
      normalized = +""
      raw_starts = []
      raw_ends = []
      raw_index = 0
      text.each_char do |char|
        norm = char.unicode_normalize(:nfkc).downcase
        norm.each_char do |norm_char|
          normalized << norm_char
          raw_starts << raw_index
          raw_ends << raw_index + 1
        end
        raw_index += 1
      end
      [ normalized, raw_starts, raw_ends ]
    end

    def merge_intervals(intervals)
      sorted = intervals.sort_by { |start_index, end_index| [ start_index, end_index ] }
      merged = [ sorted.first.dup ]
      sorted.drop(1).each do |start_index, end_index|
        if start_index <= merged.last[1]
          merged.last[1] = end_index if end_index > merged.last[1]
        else
          merged << [ start_index, end_index ]
        end
      end
      merged
    end
  end
end
