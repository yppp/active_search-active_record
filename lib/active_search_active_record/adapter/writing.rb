module ActiveSearchActiveRecord
  class Adapter < ActiveSearch::StoreAdapters::Base
    module Writing
      private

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

          removed_list = removed_ids.to_a.sort
          final_docs = final_documents.values

          if removed_list.empty?
            replace_documents(index_name, final_docs)
          elsif final_docs.empty?
            remove_documents(index_name, removed_list)
          else
            now = Time.current
            entries = prepare_replace_entries(index_name, final_docs, now: now)
            payloads = entries.map(&:first)
            final_doc_ids = payloads.map { |payload| payload[:document_id] }.uniq
            insert_document_stubs(payloads, now: now)

            all_locked_rows = lock_document_rows(index_name, removed_list + final_doc_ids)
            removed_set = removed_list.to_set
            final_set = final_doc_ids.to_set
            remove_rows = all_locked_rows.select { |_id, doc_id, _len| removed_set.include?(doc_id) }
            replace_rows = all_locked_rows.select { |_id, doc_id, _len| final_set.include?(doc_id) }

            term_deltas = Hash.new(0)
            stat_doc_deltas = Hash.new(0)
            stat_length_deltas = Hash.new(0)

            remove_documents(
              index_name, removed_list,
              locked_rows: remove_rows,
              term_deltas: term_deltas,
              stat_doc_deltas: stat_doc_deltas,
              stat_length_deltas: stat_length_deltas,
              apply_deltas: false
            )
            replace_documents(
              index_name, final_docs,
              prepared_entries: entries,
              locked_rows: replace_rows,
              term_deltas: term_deltas,
              stat_doc_deltas: stat_doc_deltas,
              stat_length_deltas: stat_length_deltas,
              apply_deltas: false
            )

            term_deltas.delete_if { |_term_id, delta| delta.zero? }
            apply_term_id_deltas(term_deltas)
            apply_stat_deltas(index_name, stat_doc_deltas, stat_length_deltas)
          end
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

      def prepare_replace_entries(index_name, documents, now: Time.current)
        documents.map do |document|
          lengths = field_lengths(document)
          payload = document_payload(index_name, document, lengths: lengths, now: now)
          [ payload, lengths ]
        end.sort_by { |payload, _lengths| [ payload[:index_name], payload[:document_id] ] }
      end

      def lock_document_rows(index_name, document_ids)
        ids = document_ids.map(&:to_s).uniq.sort
        return [] if ids.empty?

        if ids.length <= query_chunk_size
          Models::Document.where(index_name: index_name, document_id: ids)
            .order(:id).lock
            .pluck(:id, :document_id, :field_lengths_json)
        else
          # Across multiple chunks, resolve primary keys first and lock in global id order
          # so chunk boundaries cannot invert row-lock order when document_id != id order.
          resolved = pluck_in_chunks(
            Models::Document.where(index_name: index_name),
            :document_id, ids, :document_id, :id
          ).to_h
          missing = ids - resolved.keys
          if missing.any?
            # Re-read missing document_ids with a locking read so REPEATABLE READ snapshots
            # (e.g. MySQL) observe rows committed concurrently by another writer.
            resolved.merge!(
              pluck_in_chunks(
                Models::Document.where(index_name: index_name).order(:id).lock,
                :document_id, missing, :document_id, :id
              ).to_h
            )
          end
          row_ids = resolved.values.uniq.sort
          return [] if row_ids.empty?

          pluck_in_chunks(
            Models::Document.where(index_name: index_name).order(:id).lock,
            :id, row_ids, :id, :document_id, :field_lengths_json
          )
        end
      end

      def replace_documents(index_name, documents, prepared_entries: nil, locked_rows: nil,
        term_deltas: nil, stat_doc_deltas: nil, stat_length_deltas: nil, apply_deltas: true)
        return if documents.empty?

        now = Time.current
        entries = prepared_entries || prepare_replace_entries(index_name, documents, now: now)

        payloads = entries.map(&:first)
        new_lengths_by_id = entries.to_h { |payload, lengths| [ payload[:document_id], lengths ] }
        doc_ids = payloads.map { |payload| payload[:document_id] }.uniq

        if locked_rows.nil?
          # Insert stubs for new document_ids with field_lengths_json: nil so existing rows
          # stay untouched and we can lock every target row before reading prior stats.
          insert_document_stubs(payloads, now: now)
          locked_rows = lock_document_rows(index_name, doc_ids)
        end

        row_ids = {}
        stat_doc_deltas ||= Hash.new(0)
        stat_length_deltas ||= Hash.new(0)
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

        unexpected_doc_ids = row_ids.keys - doc_ids
        if unexpected_doc_ids.any? || (row_ids.length < doc_ids.length && locked_rows.length >= doc_ids.length)
          missing_doc_ids = doc_ids - row_ids.keys
          detail = unexpected_doc_ids.any? ? " (locked #{unexpected_doc_ids.join(', ')})" : ""
          raise ActiveRecord::StatementInvalid,
            "Document ID mismatch for #{missing_doc_ids.join(', ')}#{detail}: " \
            "possible collation collision on active_search_ar_documents.document_id. " \
            "On MySQL, ensure document_id uses utf8mb4_bin collation " \
            "(run `bin/rails generate active_search_active_record:upgrade` and migrate)."
        end

        if row_ids.length < doc_ids.length
          raise ActiveRecord::Deadlocked,
            "Document row was deleted concurrently before lock could be acquired"
        end

        locked_ids = row_ids.values

        upsert_documents(payloads)

        deltas = term_deltas || Hash.new(0)
        old_pairs = locked_posting_term_pairs(locked_ids)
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
            tokens = if value.is_a?(String)
              Tokenizer.tokenize(value)
            elsif value.is_a?(Array)
              Tokenizer.tokenize_elements(value)
            else
              next
            end
            next if tokens.empty?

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
        return unless apply_deltas

        deltas.delete_if { |_term_id, delta| delta.zero? }
        apply_term_id_deltas(deltas)
        apply_stat_deltas(index_name, stat_doc_deltas, stat_length_deltas)
      end

      def remove_documents(index_name, document_ids, locked_rows: nil,
        term_deltas: nil, stat_doc_deltas: nil, stat_length_deltas: nil, apply_deltas: true)
        ids = document_ids.map(&:to_s).uniq.sort
        return if ids.empty?

        rows = locked_rows.nil? ? lock_document_rows(index_name, ids) : locked_rows
        return if rows.empty?

        row_ids = rows.map(&:first)
        stat_doc_deltas ||= Hash.new(0)
        stat_length_deltas ||= Hash.new(0)
        rows.each do |_id, _document_id, old_lengths_json|
          next if old_lengths_json.nil?

          stat_doc_deltas[DOCUMENT_COUNT_FIELD] -= 1
          JSON.parse(old_lengths_json).each do |field, length|
            field_name = field.to_s
            stat_doc_deltas[field_name] -= 1
            stat_length_deltas[field_name] -= length.to_i
          end
        end

        deltas = term_deltas || Hash.new(0)
        old_pairs = locked_posting_term_pairs(row_ids)
        old_pairs.each { |term_id, _document_row_id| deltas[term_id] -= 1 }

        delete_in_chunks(Models::Posting, :document_row_id, row_ids)
        delete_in_chunks(Models::FieldValue, :document_row_id, row_ids)
        delete_in_chunks(Models::Document, :id, row_ids)

        return unless apply_deltas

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

      def locked_posting_term_pairs(document_row_ids)
        # Use a locking read (without DISTINCT for PostgreSQL compatibility) so
        # REPEATABLE READ snapshots (e.g. MySQL, including snapshots opened by
        # information_schema lookups on a cleared schema cache) observe the
        # latest committed postings for the locked documents.
        pluck_in_chunks(
          Models::Posting.order(:id).lock, :document_row_id, document_row_ids, :term_id, :document_row_id
        ).uniq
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

      def field_values_for(row_id, document)
        document.definition.fields.each_with_object([]) do |field, values|
          next if field.type == :text

          value = document.data[field.name]
          next if value.nil?

          field_values = field.multiple? ? Array.wrap(value).compact : [ value ]
          if field.multiple? && field_values.empty?
            values << {
              document_row_id: row_id,
              field: field.name.to_s,
              value_type: EMPTY_COLLECTION_VALUE_TYPE,
              string_value: nil,
              integer_value: nil,
              float_value: nil,
              boolean_value: nil,
              date_value: nil,
              datetime_value: nil
            }
            next
          end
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
      end

      def field_value_attributes(type, value)
        case type
        when :string then { string_value: value.to_s }
        when :integer then { integer_value: value.to_i }
        when :float then { float_value: value.to_f }
        when :boolean then { boolean_value: value }
        when :date then { date_value: value.to_date }
        when :datetime then { datetime_value: normalize_datetime(value) }
        else raise ArgumentError, "Unsupported filter type: #{type}"
        end
      end

      def field_lengths(document)
        document.search_fields.each_with_object({}) do |field, lengths|
          value = document.data[field]
          if value.is_a?(String)
            lengths[field.to_s] = Tokenizer.field_length(value)
          elsif value.is_a?(Array)
            elements = value.select { |item| item.is_a?(String) }
            lengths[field.to_s] = elements.sum { |element| Tokenizer.field_length(element) } unless elements.empty?
          end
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
    end
  end
end
