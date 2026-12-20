module ActiveSearchActiveRecord
  class Adapter < ActiveSearch::StoreAdapters::Base
    module Scoring
      private

      def score_documents(documents, plan, resolved_terms: nil, matched_postings: nil, tf_map: nil)
        return {} if documents.empty?

        resolved_terms ||= resolve_query_terms(plan)
        term_rows = resolved_terms[:all_rows]
        return documents.to_h { |document| [ document[:id], 0.0 ] } if term_rows.empty?

        document_ids = documents.map { |document| document[:id] }
        if matched_postings.nil? || tf_map.nil?
          matched_postings, tf_map = matched_postings_for(
            document_ids, plan, fields: plan.fields.map(&:to_s), resolved_terms: resolved_terms
          )
        end

        stats = index_stats(plan.index_name)
        averages = average_lengths(plan.index_name, plan.fields, stats: stats)
        count = stats[:document_count]
        idf_by_id = term_rows.to_h do |term_id, _term, document_frequency|
          effective_count = [ count, document_frequency ].max
          [ term_id, Math.log(1 + ((effective_count - document_frequency + 0.5) / (document_frequency + 0.5))) ]
        end
        lengths = documents.to_h do |document|
          json = document[:field_lengths_json]
          [ document[:id], json ? JSON.parse(json) : {} ]
        end

        document_ids.to_h do |document_id|
          score = 0.0
          matched_postings[document_id].each do |field, term_specs|
            length = lengths[document_id][field].to_i
            average = averages.fetch(field, 1.0)
            weight = field_weight(field)
            denom_norm = 1.2 * (0.25 + 0.75 * length / [ average, 1 ].max)

            term_specs.each do |term_id, spec|
              tf = spec == :all ? tf_map[[ document_id, field, term_id ]] : spec.size
              next if tf.nil? || tf.zero?

              idf = idf_by_id.fetch(term_id)
              score += idf * ((tf * 2.2) / (tf + denom_norm)) * weight
            end
          end
          [ document_id, score ]
        end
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
          key = field.to_s
          sum = stats[:sums][key].to_f
          count = stats[:counts][key].to_i
          [ key, count.zero? ? 1.0 : sum / count ]
        end
      end

      def field_weight(field)
        weights = options[:field_weights] || {}
        weights[field.to_sym] || weights[field.to_s] || 1.0
      end
    end
  end
end
