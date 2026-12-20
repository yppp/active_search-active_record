module ActiveSearchActiveRecord
  class Adapter < ActiveSearch::StoreAdapters::Base
    module Scoring
      private

      def score_documents(documents, plan, resolved_terms: nil)
        return {} if documents.empty?

        resolved_terms ||= resolve_query_terms(plan)
        term_rows = resolved_terms[:all_rows]
        return documents.to_h { |document| [ document[:id], 0.0 ] } if term_rows.empty?

        stats = index_stats(plan.index_name)
        averages = average_lengths(plan.index_name, plan.fields, stats: stats)
        count = stats[:document_count]
        document_ids = documents.map { |document| document[:id] }
        posting_rows = fetch_postings(
          term_ids: term_rows.map(&:first),
          document_ids: document_ids,
          fields: plan.fields.map(&:to_s),
          columns: [ :term_id, :document_row_id, :field, :term_frequency ]
        )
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
              weight = field_weight(plan.fields, posting[2])
              idf * ((tf * 2.2) / (tf + 1.2 * (0.25 + 0.75 * length / [ average, 1 ].max))) * weight
            end
          end
          [ document_id, score ]
        end
      end

      def score_for(document, plan)
        score_documents([ document ], plan).fetch(document[:id], 0.0)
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
    end
  end
end
