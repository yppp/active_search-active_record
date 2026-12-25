module ActiveSearchActiveRecord
  class Adapter < ActiveSearch::StoreAdapters::Base
    module QueryBuilding
      private

      def build_raw_query(index, query_context, routing:)
        QueryPlan.new(
          index_name: index.index_name.to_s,
          fields: query_context.fields || index.definition.search_fields,
          operator: query_context.operator || :and,
          clauses: QueryParser.new.parse(query_context.query),
          has_query: query_context.query.present?,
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
        ensure_tables_exist!
        resolved_terms = resolve_query_terms(raw_query)
        matched_ids = candidate_ids(raw_query, resolved_terms: resolved_terms)
        field_values = load_field_values(matched_ids, raw_query)
        filtered_ids = matched_ids.select do |document_id|
          conditions_match?(document_id, raw_query.conditions, field_values)
        end
        total = filtered_ids.length

        document_rows = load_document_rows(raw_query.index_name, filtered_ids)
        matched_postings, tf_map = matched_postings_for(
          filtered_ids, raw_query, fields: raw_query.fields.map(&:to_s), resolved_terms: resolved_terms
        )
        scores = score_documents(document_rows, raw_query, resolved_terms: resolved_terms,
          matched_postings: matched_postings, tf_map: tf_map)
        sort_values = load_sort_values(filtered_ids, raw_query, field_values)

        sorted = document_rows.sort do |left, right|
          compare_documents(left, right, raw_query, scores, sort_values)
        end
        offset = [ raw_query.offset.to_i, 0 ].max
        limit = if raw_query.limit.nil? || !raw_query.limit.respond_to?(:to_i)
          nil
        else
          [ raw_query.limit.to_i, 0 ].max
        end
        page = limit.nil? ? sorted.drop(offset) : sorted.drop(offset).first(limit)
        matched_terms_map = preload_matched_terms(page, raw_query, resolved_terms: resolved_terms,
          matched_postings: matched_postings)

        { total: total, results: page.map { |document| result_for(document, raw_query, scores[document[:id]], matched_terms_map) } }
      end

      def resolve_query_terms(plan)
        exact_terms = plan.clauses.flat_map { |clause| clause.prefix ? clause.terms[0...-1] : clause.terms }.uniq
        exact_by_term = {}
        if exact_terms.any?
          pluck_in_chunks(
            Models::Term.where(index_name: plan.index_name),
            :term, exact_terms, :id, :term, :document_frequency
          ).each { |row| exact_by_term[row[1]] = row }
        end

        prefix_by_term = {}
        prefixes = plan.clauses.select(&:prefix).filter_map { |clause| clause.terms.last }.uniq
        if prefixes.any?
          like_sql = prefix_like_sql
          prefixes.each_slice(query_chunk_size) do |prefix_slice|
            condition = prefix_slice.map { like_sql }.join(" OR ")
            patterns = prefix_slice.map { |prefix| prefix_like_pattern(prefix) }
            rows = Models::Term.where(index_name: plan.index_name)
              .where(condition, *patterns)
              .pluck(:id, :term, :document_frequency)
            prefix_slice.each do |prefix|
              prefix_by_term[prefix] = rows.select { |_id, term, _df| term.start_with?(prefix) }
            end
          end
        end

        all_rows = (exact_by_term.values + prefix_by_term.values.flatten(1)).uniq(&:first)
        { exact: exact_by_term, prefix: prefix_by_term, all_rows: all_rows }
      end

      def fetch_postings(term_ids:, document_ids:, fields:, columns:, join_term: false)
        return [] if term_ids.empty? || document_ids.empty? || fields.empty?

        rows = []
        document_ids.each_slice(query_chunk_size) do |doc_slice|
          term_ids.each_slice(query_chunk_size) do |term_slice|
            scope = Models::Posting.where(term_id: term_slice, document_row_id: doc_slice, field: fields)
            scope = scope.joins(:term) if join_term
            rows.concat(scope.pluck(*columns))
          end
        end
        rows
      end

      def matched_postings_for(document_ids, plan, fields:, resolved_terms:, postings: nil)
        matches = Hash.new { |hash, doc_id| hash[doc_id] = Hash.new { |field_hash, field| field_hash[field] = {} } }
        return [ matches, {} ] if document_ids.empty? || fields.empty? || plan.clauses.empty?

        term_rows = resolved_terms[:all_rows]
        return [ matches, {} ] if term_rows.empty?

        need_positions = plan.clauses.any?(&:phrase)
        columns = [ :term_id, :document_row_id, :field, :term_frequency ]
        columns << :positions_json if need_positions
        postings ||= fetch_postings(
          term_ids: term_rows.map(&:first),
          document_ids: document_ids,
          fields: fields,
          columns: columns
        )

        by_doc_term = Hash.new { |hash, doc_id| hash[doc_id] = Hash.new { |term_hash, tid| term_hash[tid] = [] } }
        by_doc_field = Hash.new { |hash, doc_id| hash[doc_id] = Hash.new { |field_hash, field| field_hash[field] = {} } }
        tf_map = {}
        positions_raw = {}

        postings.each do |row|
          term_id, doc_id, field, tf, pos_json = row
          by_doc_term[doc_id][term_id] << field
          by_doc_field[doc_id][field][term_id] = true
          tf_map[[ doc_id, field, term_id ]] = tf
          positions_raw[[ doc_id, field, term_id ]] = pos_json if need_positions
        end

        parsed_positions = {}
        positions_for = lambda do |doc_id, field, term_id|
          key = [ doc_id, field, term_id ]
          parsed_positions[key] ||= begin
            json = positions_raw[key]
            json ? JSON.parse(json).to_set : Set.new
          end
        end

        record_all = lambda do |doc_id, term_id|
          by_doc_term[doc_id][term_id].each do |field|
            matches[doc_id][field][term_id] = :all
          end
        end

        record_position = lambda do |doc_id, field, term_id, pos|
          current = matches[doc_id][field][term_id]
          next if current == :all

          (matches[doc_id][field][term_id] = current || Set.new) << pos
        end

        plan.clauses.each do |clause|
          if clause.prefix
            next if clause.terms.empty?

            exact_terms = clause.terms[0...-1].uniq
            exact_ids = exact_terms.filter_map { |term| resolved_terms[:exact][term]&.first }
            next if exact_ids.length < exact_terms.length

            prefix_ids = resolved_terms[:prefix].fetch(clause.terms.last, []).map(&:first)
            next if prefix_ids.empty?

            document_ids.each do |doc_id|
              doc_terms = by_doc_term[doc_id]
              next unless exact_ids.all? { |tid| doc_terms.key?(tid) }

              matched_prefix_ids = prefix_ids.select { |tid| doc_terms.key?(tid) }
              next if matched_prefix_ids.empty?

              exact_ids.each { |tid| record_all.call(doc_id, tid) }
              matched_prefix_ids.each { |tid| record_all.call(doc_id, tid) }
            end
          elsif clause.phrase
            next if clause.terms.empty?

            clause_term_ids = clause.terms.map { |term| resolved_terms[:exact][term]&.first }
            next if clause_term_ids.any?(&:nil?)

            req_ids = clause_term_ids.uniq
            offsets = clause.positions || Array.new(clause.terms.length) { |index| index }

            document_ids.each do |doc_id|
              doc_terms = by_doc_term[doc_id]
              next unless req_ids.all? { |tid| doc_terms.key?(tid) }

              by_doc_field[doc_id].each do |field, field_terms|
                next unless req_ids.all? { |tid| field_terms.key?(tid) }

                pos_sets = clause_term_ids.map { |tid| positions_for.call(doc_id, field, tid) }
                next if pos_sets.any?(&:empty?)

                anchor_index = pos_sets.each_index.min_by { |index| pos_sets[index].size }
                anchor_offset = offsets[anchor_index]

                pos_sets[anchor_index].each do |anchor_pos|
                  base = anchor_pos - anchor_offset
                  next unless clause_term_ids.each_index.all? { |index| pos_sets[index].include?(base + offsets[index]) }

                  clause_term_ids.each_with_index do |tid, index|
                    record_position.call(doc_id, field, tid, base + offsets[index])
                  end
                end
              end
            end
          else
            required_terms = clause.terms.uniq
            next if required_terms.empty?

            req_ids = required_terms.filter_map { |term| resolved_terms[:exact][term]&.first }
            next if req_ids.length < required_terms.length

            document_ids.each do |doc_id|
              doc_terms = by_doc_term[doc_id]
              next unless req_ids.all? { |tid| doc_terms.key?(tid) }

              req_ids.each { |tid| record_all.call(doc_id, tid) }
            end
          end
        end

        [ matches, tf_map ]
      end

      def candidate_ids(plan, resolved_terms: nil)
        scope = Models::Document.where(index_name: plan.index_name)
        if plan.clauses.empty?
          return plan.has_query ? [] : scope.pluck(:id)
        end

        resolved_terms ||= resolve_query_terms(plan)
        clause_candidates = plan.clauses.map { |clause| documents_for_clause(plan, clause, resolved_terms: resolved_terms) }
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

      def documents_for_clause(plan, clause, resolved_terms: nil)
        resolved_terms ||= resolve_query_terms(plan)
        fields = plan.fields.map(&:to_s)
        if clause.prefix
          return Set.new if clause.terms.empty?

          prefix_term = clause.terms.last
          term_ids = resolved_terms[:prefix].fetch(prefix_term, []).map(&:first)
          return Set.new if term_ids.empty?

          prefix_docs = pluck_in_chunks(
            Models::Posting.distinct.where(field: fields),
            :term_id, term_ids, :document_row_id
          ).to_set

          exact_terms = clause.terms[0...-1].uniq
          return prefix_docs if exact_terms.empty?

          return prefix_docs & documents_for_exact_terms(exact_terms, fields, resolved_terms)
        end

        required_terms = clause.terms.uniq
        return Set.new if required_terms.empty?

        document_ids = documents_for_exact_terms(required_terms, fields, resolved_terms)
        return document_ids unless clause.phrase

        term_ids = required_terms.filter_map { |term| resolved_terms[:exact][term]&.first }
        filter_phrase_matches(document_ids, term_ids, plan, clause)
      end

      def documents_for_exact_terms(required_terms, fields, resolved_terms)
        term_ids = required_terms.filter_map { |term| resolved_terms[:exact][term]&.first }
        return Set.new if term_ids.length < required_terms.length

        if required_terms.length == 1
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
      end

      def filter_phrase_matches(document_ids, term_ids, plan, clause)
        return Set.new if document_ids.empty?

        rows = fetch_postings(
          term_ids: term_ids,
          document_ids: document_ids.to_a,
          fields: plan.fields.map(&:to_s),
          columns: [ :document_row_id, :field, "#{Models::Term.table_name}.term", :positions_json ],
          join_term: true
        )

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
          if value_type == EMPTY_COLLECTION_VALUE_TYPE
            values[document_id][field] ||= []
            next
          end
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
          present = !values.nil?
          return condition.negated? ? present : !present
        end

        matched = if condition.value.is_a?(Range)
          values&.any? { |value| range_match?(value, condition.value) } || false
        else
          expected = Array.wrap(condition.value)
          values&.any? { |value| expected.any? { |candidate| value_match?(value, candidate) } } || false
        end
        matched = true if condition.include_missing? && values.nil?

        condition.negated? ? !matched : matched
      end

      def value_match?(value, candidate)
        if datetime_value?(value) && datetime_value?(candidate)
          normalize_datetime(value) == normalize_datetime(candidate)
        else
          value == candidate
        end
      end

      def range_match?(value, range)
        lower = range.begin
        upper = range.end
        if datetime_value?(value)
          value = normalize_datetime(value)
          lower = normalize_datetime(lower) if datetime_value?(lower)
          upper = normalize_datetime(upper) if datetime_value?(upper)
        end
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
    end
  end
end
