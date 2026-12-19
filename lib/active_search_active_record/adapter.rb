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
    ].freeze

    INSERT_CHUNK_SIZE = 500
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
      connection = ActiveRecord::Base.connection
      TABLE_NAMES.all? { |table| connection.data_source_exists?(table) }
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
      end
    ensure
      invalidate_field_length_cache(index_name) if index_name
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

    def ensure_tables_exist!
      missing = TABLE_NAMES.reject { |table| ActiveRecord::Base.connection.data_source_exists?(table) }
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
      invalidate_field_length_cache(index_name)
    end

    def delete(index, id, routing: nil)
      ensure_tables_exist!
      index_name = index.index_name.to_s
      with_write_retry { remove_documents(index_name, [ id.to_s ]) }
      invalidate_field_length_cache(index_name)
    end

    def flush(index, operations, **options)
      ensure_tables_exist!
      index_name = index.index_name.to_s
      with_write_retry do
        final_documents = {}
        touched_terms = Set.new
        removed_ids = Set.new

        operations.each do |operation, args|
          case operation
          when :add
            document, = args
            final_documents[document.id.to_s] = document
            touched_terms.merge(terms_for(document))
            removed_ids.delete(document.id.to_s)
          when :remove
            id, = args
            final_documents.delete(id.to_s)
            removed_ids << id.to_s
          end
        end

        remove_documents(index_name, removed_ids.to_a, preserve_terms: touched_terms)
        replace_documents(index_name, final_documents.values, preserve_terms: touched_terms)
      end
      invalidate_field_length_cache(index_name)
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

    def replace_documents(index_name, documents, preserve_terms: Set.new)
      return if documents.empty?

      payloads = documents.map { |document| document_payload(index_name, document) }
        .sort_by { |payload| [ payload[:index_name], payload[:document_id] ] }
      upsert_documents(payloads)
      doc_ids = payloads.map { |payload| payload[:document_id] }
      locked_rows = Models::Document.where(index_name: index_name, document_id: doc_ids)
        .order(:id).lock.pluck(:id, :document_id)
      row_ids = locked_rows.to_h { |id, document_id| [ document_id, id ] }
      locked_ids = row_ids.values

      Models::Posting.where(document_row_id: locked_ids).delete_all
      Models::FieldValue.where(document_row_id: locked_ids).delete_all

      posting_rows = []
      field_value_rows = []
      new_terms = Set.new

      documents.each do |document|
        row_id = row_ids.fetch(document.id.to_s)
        document.search_fields.each do |field|
          value = document.data[field]
          next unless value.is_a?(String)

          tokens = Tokenizer.tokenize(value)
          tokens.group_by(&:term).each do |term_text, postings|
            new_terms << term_text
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

      ensure_terms(index_name, new_terms | preserve_terms)
      term_ids = term_ids_for(index_name, new_terms)
      posting_rows.each { |row| row[:term_id] = term_ids.fetch(row[:term_text]) }
      insert_rows(Models::Posting, posting_rows.map { |row| row.except(:term_text) })
      insert_rows(Models::FieldValue, field_value_rows)
      recompute_all_frequencies(index_name)
    end

    def remove_documents(index_name, document_ids, preserve_terms: Set.new)
      ids = document_ids.map(&:to_s).uniq
      return if ids.empty?

      rows = Models::Document.where(index_name: index_name, document_id: ids).order(:id).lock.pluck(:id, :document_id)
      return if rows.empty?

      row_ids = rows.map(&:first)
      old_terms = Models::Posting.where(document_row_id: row_ids).distinct.pluck(:term_id, :document_row_id)
      Models::Posting.where(document_row_id: row_ids).delete_all
      Models::FieldValue.where(document_row_id: row_ids).delete_all
      Models::Document.where(id: row_ids).delete_all

      decrement_frequencies(old_terms)
      recompute_all_frequencies(index_name)
      ensure_terms(index_name, preserve_terms)
    end

    def document_payload(index_name, document)
      now = Time.current
      {
        index_name: index_name,
        document_id: document.id.to_s,
        fields_json: JSON.generate(serializable_fields(document.data)),
        field_lengths_json: JSON.generate(field_lengths(document)),
        created_at: now,
        updated_at: now
      }
    end

    def upsert_documents(rows)
      options = { update_only: %i[fields_json field_lengths_json] }
      if ActiveRecord::Base.connection.supports_insert_conflict_target?
        options[:unique_by] = %i[index_name document_id]
      end
      rows.each_slice(INSERT_CHUNK_SIZE) do |slice|
        Models::Document.upsert_all(slice, **options)
      end
    end

    def document_row_ids(index_name, document_ids)
      Models::Document.where(index_name: index_name, document_id: document_ids)
        .pluck(:document_id, :id).to_h
    end

    def ensure_terms(index_name, terms)
      rows = terms.map do |term|
        { index_name: index_name, term: term, document_frequency: 0 }
      end
      return if rows.empty?

      options = {}
      if ActiveRecord::Base.connection.supports_insert_conflict_target?
        options[:unique_by] = %i[index_name term]
      end
      rows.each_slice(INSERT_CHUNK_SIZE) do |slice|
        Models::Term.insert_all(slice, **options)
      end
    end

    def term_ids_for(index_name, terms)
      term_list = terms.to_a
      return {} if term_list.empty?

      resolved = Models::Term.where(index_name: index_name, term: term_list).pluck(:term, :id).to_h
      missing = term_list - resolved.keys
      if missing.any?
        # Re-read with a locking read so REPEATABLE READ snapshots (e.g. MySQL)
        # observe term rows committed concurrently by another writer.
        resolved.merge!(
          Models::Term.where(index_name: index_name, term: missing)
            .order(:id).lock.pluck(:term, :id).to_h
        )
      end
      resolved
    end

    def insert_rows(model, rows, options = {})
      rows.each_slice(INSERT_CHUNK_SIZE) do |slice|
        model.insert_all!(slice, **options)
      end
    end

    def increment_frequencies(index_name, document_terms)
      deltas = Hash.new(0)
      document_terms.each_value do |terms|
        terms.each { |term| deltas[[ index_name, term ]] += 1 }
      end
      by_term = deltas.group_by { |(entry_index, term), _delta| entry_index }
      by_term.each do |entry_index, entries|
        term_ids = term_ids_for(entry_index, entries.map { |(_index, term), _delta| term })
        term_deltas = entries.to_h do |(_entry_index, term), delta|
          [ term_ids.fetch(term), delta ]
        end
        apply_term_id_deltas(term_deltas)
      end
    end

    def decrement_frequencies(old_terms)
      deltas = Hash.new(0)
      old_terms.each do |term_id, _document_row_id|
        deltas[term_id] += 1
      end
      apply_term_id_deltas(deltas)
    end

    def recompute_frequencies(index_name, term_ids)
      return if term_ids.empty?

      counts = Models::Posting.where(term_id: term_ids).distinct.pluck(:term_id, :document_row_id)
        .group_by(&:first).transform_values(&:length)
      deltas = term_ids.to_h do |term_id|
        [ term_id, counts.fetch(term_id, 0) ]
      end
      term_ids.each_slice(100) do |slice|
        cases = slice.map do |term_id|
          "WHEN #{term_id.to_i} THEN #{deltas.fetch(term_id).to_i}"
        end.join(" ")
        Models::Term.where(id: slice).update_all(
          "document_frequency = CASE id #{cases} ELSE document_frequency END"
        )
      end
    end

    def recompute_all_frequencies(index_name)
      counts = Models::Posting.joins(:term)
        .where(active_search_ar_terms: { index_name: index_name })
        .distinct.pluck(:term_id, :document_row_id)
        .group_by(&:first).transform_values(&:length)
      Models::Term.where(index_name: index_name).find_each do |term|
        term.update_columns(document_frequency: counts.fetch(term.id, 0))
      end
    end

    def apply_term_id_deltas(deltas)
      deltas.each_slice(100) do |slice|
        cases = slice.map do |term_id, delta|
          "WHEN #{term_id.to_i} THEN document_frequency + #{delta.to_i}"
        end.join(" ")
        ids = slice.map(&:first)
        Models::Term.where(id: ids).update_all(
          "document_frequency = CASE id #{cases} ELSE document_frequency END"
        )
      end
    end

    def reset_frequencies(term_ids)
      return if term_ids.empty?

      Models::Term.where(id: term_ids).update_all(document_frequency: 0)
    end

    def terms_for(document)
      document.search_fields.each_with_object(Set.new) do |field, terms|
        value = document.data[field]
        next unless value.is_a?(String)

        Tokenizer.tokenize(value).each { |token| terms << token.term }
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

      { total: total, results: page.map { |document| result_for(document, raw_query, scores[document[:id]]) } }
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
      scope.where(id: ids.to_a).pluck(:id)
    end

    def documents_for_clause(plan, clause)
      term_scope = Models::Term.where(index_name: plan.index_name)
      if clause.prefix
        term_scope = term_scope.where("term LIKE ?", "#{clause.terms.first}%")
        term_ids = term_scope.pluck(:id)
        return Set.new if term_ids.empty?

        postings = Models::Posting.where(term_id: term_ids, field: plan.fields.map(&:to_s))
        return postings.distinct.pluck(:document_row_id).to_set
      end

      required_terms = clause.terms.uniq
      return Set.new if required_terms.empty?

      term_ids = term_scope.where(term: required_terms).pluck(:id)
      return Set.new if term_ids.length < required_terms.length

      postings = Models::Posting.where(term_id: term_ids, field: plan.fields.map(&:to_s))
      document_ids = if required_terms.length == 1
        postings.distinct.pluck(:document_row_id).to_set
      else
        postings.group(:document_row_id)
          .having("COUNT(DISTINCT term_id) = ?", required_terms.length)
          .pluck(:document_row_id)
          .to_set
      end
      return document_ids unless clause.phrase

      document_ids.select { |id| phrase_matches?(id, plan, clause) }.to_set
    end

    def phrase_matches?(document_id, plan, clause)
      term_ids = Models::Term.where(index_name: plan.index_name, term: clause.terms).pluck(:id)
      rows = Models::Posting.where(term_id: term_ids, document_row_id: document_id,
        field: plan.fields.map(&:to_s)).joins(:term)
        .pluck(:field, "active_search_ar_terms.term", :positions_json)
      rows.group_by(&:first).any? do |_field, postings|
        positions_by_term = postings.to_h { |_field, term, json| [ term, JSON.parse(json).sort ] }
        phrase_positions_match?(positions_by_term, clause)
      end
    end

    def phrase_positions_match?(positions_by_term, clause)
      starts = clause.terms.map { |term| positions_by_term[term] || [] }
      starts.first&.any? do |position|
        clause.terms.each_with_index.all? do |_term, offset|
          starts[offset]&.include?(position + offset)
        end
      end
    end

    def load_document_rows(index_name, ids)
      Models::Document.where(index_name: index_name, id: ids)
        .pluck(:id, :document_id, :fields_json, :field_lengths_json)
        .map do |id, document_id, fields_json, lengths_json|
          { id: id, document_id: document_id, fields_json: fields_json, field_lengths_json: lengths_json }
        end
    end

    def load_field_values(document_ids, plan)
      fields = condition_fields(plan.conditions) + sort_fields(plan.sort)
      return Hash.new { |hash, key| hash[key] = {} } if document_ids.empty? || fields.empty?

      rows = Models::FieldValue.where(document_row_id: document_ids, field: fields.uniq)
        .pluck(:document_row_id, :field, :value_type, :string_value, :integer_value, :float_value,
          :boolean_value, :date_value, :datetime_value)
      values = Hash.new { |hash, key| hash[key] = {} }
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
          comparison = compare_sort_values(
            sort_values[field_name.to_s][left[:id]],
            sort_values[field_name.to_s][right[:id]]
          )
          comparison = -comparison if direction.to_sym == :desc
          comparison
        end
        return comparison if comparison && !comparison.zero?
      end
      comparison = scores[right[:id]].to_f <=> scores[left[:id]].to_f if plan.sort.empty? && !plan.clauses.empty?
      return comparison if comparison && !comparison.zero?

      left[:id] <=> right[:id]
    end

    def compare_sort_values(left, right)
      left_missing = left.nil?
      right_missing = right.nil?
      return 1 if left_missing && !right_missing
      return -1 if !left_missing && right_missing
      return 0 if left_missing && right_missing

      case left
      when Numeric then left <=> right
      when Time, DateTime then left <=> right
      when Date then left <=> right
      else left.to_s <=> right.to_s
      end
    end

    def result_for(document, plan, score = nil)
      selected_fields = selected_hit_fields(plan)
      deserialized = deserialize_fields(document[:fields_json]).slice(*selected_fields)
      fields = cast_fields(deserialized, plan.definition)
      {
        id: document[:document_id],
        score: score || score_for(document, plan),
        fields: fields,
        highlights: highlights_for(document, plan)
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

      term_rows = Models::Term.where(index_name: plan.index_name, term: terms).pluck(:id, :term, :document_frequency)
      if plan.clauses.any?(&:prefix)
        term_rows.concat(prefix_term_rows(plan))
        term_rows.uniq!(&:first)
      end
      return documents.to_h { |document| [ document[:id], 0.0 ] } if term_rows.empty?

      averages = average_lengths(plan.index_name, plan.fields)
      count = document_count(plan)
      document_ids = documents.map { |document| document[:id] }
      posting_rows = Models::Posting.where(term_id: term_rows.map(&:first), document_row_id: document_ids)
        .pluck(:term_id, :document_row_id, :field, :term_frequency)
      postings_by_term = posting_rows.group_by(&:first).transform_values do |rows|
        rows.group_by { |row| row[1] }
      end
      lengths = documents.to_h { |document| [ document[:id], JSON.parse(document[:field_lengths_json]) ] }
      term_by_id = term_rows.to_h { |row| [ row[0], row ] }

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

      condition = prefixes.map { "term LIKE ?" }.join(" OR ")
      patterns = prefixes.map { |prefix| "#{prefix}%" }
      Models::Term.where(index_name: plan.index_name)
        .where(condition, *patterns)
        .pluck(:id, :term, :document_frequency)
    end

    def document_count(plan)
      Models::Document.where(index_name: plan.index_name).count
    end

    def average_lengths(index_name, fields)
      cache = field_length_cache(index_name)
      fields.to_h do |field|
        sum = cache[:sums][field.to_s].to_f
        count = cache[:counts][field.to_s].to_i
        [ field, count.zero? ? 1.0 : sum / count ]
      end
    end

    def field_length_cache(index_name)
      @field_length_cache ||= {}
      @field_length_cache[index_name] ||= begin
        sums = Hash.new(0)
        counts = Hash.new(0)
        Models::Document.where(index_name: index_name).pluck(:field_lengths_json).each do |json|
          JSON.parse(json).each do |field, length|
            sums[field.to_s] += length.to_i
            counts[field.to_s] += 1
          end
        end
        { sums: sums, counts: counts }
      end
    end

    def invalidate_field_length_cache(index_name)
      @field_length_cache&.delete(index_name)
    end

    def field_weight(fields, field)
      weights = options[:field_weights] || {}
      weights[field.to_sym] || weights[field.to_s] || 1.0
    end

    def highlights_for(document, plan)
      return {} unless plan.highlight_opts

      fields = ActiveSearch::Highlighting.fields_for(plan.fields.map(&:to_s), plan.highlight_opts)
      document_fields = deserialize_fields(document[:fields_json])
      fields.each_with_object({}) do |field, highlights|
        text = document_fields[field.to_sym]
        next unless text.is_a?(String)

        matched_terms = matching_terms_in_field(plan, field.to_s, document[:id])
        next if matched_terms.empty?
        marked = mark_matches(text, matched_terms)
        field_options = plan.highlight_opts.for_field(field.to_sym)
        marked = snippet(marked, field_options) if field_options.snippet?
        fragment = ActiveSearch::Highlighting.fragment(marked, field_options)
        highlights[field.to_sym] = fragment if fragment
      end
    end

    def matching_terms_in_field(plan, field, document_id)
      plan.clauses.flat_map do |clause|
        if clause.prefix
          prefix = clause.terms.first
          Models::Term.where(index_name: plan.index_name)
            .where("term LIKE ?", "#{prefix}%")
            .joins(:postings)
            .where(postings: { document_row_id: document_id, field: field })
            .pluck(:term)
        else
          clause.terms.select do |term|
            Models::Posting.joins(:term)
              .where(term_id: Models::Term.where(index_name: plan.index_name, term: term).select(:id),
                document_row_id: document_id, field: field)
              .exists?
          end
        end
      end.uniq
    end

    def snippet(marked, field_options)
      case field_options.snippet_unit
      when :words
        words = marked.split(/\s+/)
        return marked if words.length <= field_options.snippet_value

        center = words.index { |word| word.include?(ActiveSearch::Highlighting::STORE_OPEN_MARKER) } || 0
        start = [ center - field_options.snippet_value / 2, 0 ].max
        finish = [ start + field_options.snippet_value, words.length ].min
        selected = words[start...finish].join(" ")
        selected = "#{ActiveSearch::Highlighting::SNIPPET_ELLIPSIS} #{selected}" if start.positive?
        selected = "#{selected} #{ActiveSearch::Highlighting::SNIPPET_ELLIPSIS}" if finish < words.length
        selected
      when :characters
        characters = field_options.snippet_value
        return marked if marked.length <= characters

        center = marked.index(ActiveSearch::Highlighting::STORE_OPEN_MARKER) || 0
        start = [ center - characters / 2, 0 ].max
        finish = [ start + characters, marked.length ].min
        selected = marked[start...finish]
        selected = "#{ActiveSearch::Highlighting::SNIPPET_ELLIPSIS} #{selected}" if start.positive?
        selected = "#{selected} #{ActiveSearch::Highlighting::SNIPPET_ELLIPSIS}" if finish < marked.length
        selected
      else
        marked
      end
    end

    def mark_matches(text, terms)
      terms.each do |term|
        text = text.gsub(/#{Regexp.escape(term)}/i) do |match|
          "#{ActiveSearch::Highlighting::STORE_OPEN_MARKER}#{match}#{ActiveSearch::Highlighting::STORE_CLOSE_MARKER}"
        end
      end
      text
    end
  end
end
