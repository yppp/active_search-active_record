module ActiveSearchActiveRecord
  class Adapter < ActiveSearch::StoreAdapters::Base
    module Highlighting
      private

      def highlights_for(document, plan, matched_terms_map = nil, document_fields: nil)
        return {} unless plan.highlight_opts

        fields = ActiveSearch::Highlighting.fields_for(plan.fields.map(&:to_s), plan.highlight_opts)
        document_fields ||= deserialize_fields(document[:fields_json])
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

      def preload_matched_terms(documents, plan, resolved_terms: nil)
        return {} if !plan.highlight_opts || documents.empty?

        fields = ActiveSearch::Highlighting.fields_for(plan.fields.map(&:to_s), plan.highlight_opts).map(&:to_s)
        return {} if fields.empty?

        resolved_terms ||= resolve_query_terms(plan)
        term_ids = resolved_terms[:all_rows].map(&:first)
        return {} if term_ids.empty?

        rows = fetch_postings(
          term_ids: term_ids,
          document_ids: documents.map { |document| document[:id] },
          fields: fields,
          columns: [ :document_row_id, :field, "#{Models::Term.table_name}.term" ],
          join_term: true
        )

        matched = Hash.new { |hash, key| hash[key] = [] }
        rows.each do |doc_id, field, term|
          matched[[ doc_id, field ]] << term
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
            pattern = /(?<!#{Tokenizer::NON_CJK_WORD_CHAR})#{escaped}(?!#{Tokenizer::NON_CJK_WORD_CHAR})/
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
end
