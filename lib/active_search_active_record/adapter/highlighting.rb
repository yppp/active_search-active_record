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
          matched_terms = matched_terms_map[[ document[:id], field.to_s ]]
          next if matched_terms.nil? || matched_terms.empty?

          marked = if text.is_a?(String)
            mark_field_text(text, matched_terms)
          elsif text.is_a?(Array)
            offset = 0
            parts = []
            text.each do |element|
              next unless element.is_a?(String)

              parts << mark_field_text(element, matched_terms, start_position: offset)
              offset += Tokenizer.field_length(element) + 1
            end
            next if parts.empty?

            parts.join(" ")
          else
            next
          end
          field_options = plan.highlight_opts.for_field(field.to_sym)
          marked = snippet(marked, field_options) if field_options.snippet?
          fragment = ActiveSearch::Highlighting.fragment(marked, field_options)
          highlights[field.to_sym] = fragment if fragment
        end
      end

      def mark_field_text(text, matched_terms, start_position: 0)
        if matched_terms.is_a?(Hash)
          mark_matches(text, nil, term_positions: matched_terms, start_position: start_position)
        else
          mark_matches(text, matched_terms, start_position: start_position)
        end
      end

      def preload_matched_terms(documents, plan, resolved_terms: nil, matched_postings: nil)
        return {} if !plan.highlight_opts || documents.empty?

        fields = ActiveSearch::Highlighting.fields_for(plan.fields.map(&:to_s), plan.highlight_opts).map(&:to_s)
        return {} if fields.empty?

        resolved_terms ||= resolve_query_terms(plan)
        term_rows = resolved_terms[:all_rows]
        return {} if term_rows.empty?

        term_name_by_id = term_rows.to_h { |term_id, term, _df| [ term_id, term ] }
        document_ids = documents.map { |document| document[:id] }
        matched_postings ||= matched_postings_for(
          document_ids, plan, fields: plan.fields.map(&:to_s), resolved_terms: resolved_terms
        ).first

        matched = {}
        document_ids.each do |doc_id|
          doc_fields = matched_postings[doc_id]
          next if doc_fields.nil? || doc_fields.empty?

          fields.each do |field|
            term_specs = doc_fields[field]
            next if term_specs.nil? || term_specs.empty?

            matched[[ doc_id, field ]] = term_specs.each_with_object({}) do |(term_id, spec), hash|
              term = term_name_by_id[term_id]
              hash[term] = spec if term
            end
          end
        end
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
        return "" if word_count <= 0

        words = marked.split
        return marked if words.length <= word_count

        open_marker = ActiveSearch::Highlighting::STORE_OPEN_MARKER
        center = words.index { |word| word.include?(open_marker) } || 0
        start = [ center - word_count / 2, 0 ].max
        finish = [ start + word_count, words.length ].min
        start = [ finish - word_count, 0 ].max if finish - start < word_count && start.positive?
        selected = balance_markers(words[start...finish].join(" "))
        selected = "#{ActiveSearch::Highlighting::SNIPPET_ELLIPSIS} #{selected}" if start.positive?
        selected = "#{selected} #{ActiveSearch::Highlighting::SNIPPET_ELLIPSIS}" if finish < words.length
        selected
      end

      def character_snippet(marked, characters)
        return "" if characters <= 0

        open_marker = ActiveSearch::Highlighting::STORE_OPEN_MARKER
        close_marker = ActiveSearch::Highlighting::STORE_CLOSE_MARKER
        marker_chars = "#{Regexp.escape(open_marker)}#{Regexp.escape(close_marker)}"
        marker_pattern = /[#{marker_chars}]|[^#{marker_chars}]+/

        segments = []
        plain_length = 0
        center = nil
        marked.scan(marker_pattern) do |part|
          if part == open_marker
            center ||= plain_length
            segments << :open
          elsif part == close_marker
            segments << :close
          else
            part.scan(/\X/) do |cluster|
              segments << cluster
              plain_length += 1
            end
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

        segments.each do |segment|
          case segment
          when :open
            in_mark = true
            if position >= start && position < finish
              selected << open_marker
              started_mark = true
            end
          when :close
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
              selected << segment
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
        balanced.gsub("#{open_marker}#{close_marker}", "")
      end

      def mark_matches(text, terms, term_positions: nil, start_position: 0)
        open_marker = ActiveSearch::Highlighting::STORE_OPEN_MARKER
        close_marker = ActiveSearch::Highlighting::STORE_CLOSE_MARKER
        markers = "#{open_marker}#{close_marker}"
        lookup = term_positions || (terms.empty? ? {} : terms.reject(&:empty?).to_h { |term| [ term, :all ] })
        return text.delete(markers) if lookup.empty?

        # Keep embedded markers as non-word separators during normalization and scanning
        # so tokens and positions match Tokenizer.tokenize; strip them only on output.
        normalized, raw_starts, raw_ends = normalize_with_offsets(text)
        intervals = []
        position = start_position

        Tokenizer.scan_runs_with_offsets(normalized) do |run, kind, match_start, match_end|
          if kind == :cjk
            chars = run.chars
            char_indices = if match_end - match_start == chars.length
              nil
            else
              (match_start...match_end).reject { |i| normalized[i].match?(Tokenizer::VARIATION_SELECTOR) }
            end
            chars.each_with_index do |char, offset|
              spec = lookup[char]
              if spec && (spec == :all || spec.include?(position + offset))
                idx = char_indices ? char_indices[offset] : match_start + offset
                intervals << [ raw_starts[idx], raw_ends[idx] ] if idx && idx < raw_starts.length
              end
            end
            chars.each_cons(2).with_index do |(left, right), offset|
              bigram = left + right
              spec = lookup[bigram]
              if spec && (spec == :all || spec.include?(position + offset))
                start_idx = char_indices ? char_indices[offset] : match_start + offset
                end_idx = char_indices ? char_indices[offset + 1] : start_idx + 1
                intervals << [ raw_starts[start_idx], raw_ends[end_idx] ] if start_idx && end_idx && end_idx < raw_starts.length
              end
            end
            position += chars.length
          else
            spec = lookup[run]
            if spec && (spec == :all || spec.include?(position))
              intervals << [ raw_starts[match_start], raw_ends[match_end - 1] ] if match_end > match_start
            end
            position += 1
          end
        end
        return text.delete(markers) if intervals.empty?

        merged = merge_intervals(intervals)
        chars = text.chars
        result = +""
        cursor = 0
        merged.each do |start_index, end_index|
          result << chars[cursor...start_index].join.delete(markers) if start_index > cursor
          segment = chars[start_index...end_index].join.delete(markers)
          result << open_marker << segment << close_marker unless segment.empty?
          cursor = end_index
        end
        result << chars[cursor..].join.delete(markers) if cursor < chars.length
        result
      end

      COMBINING_MARK_START = /\A\p{M}/
      # Ruby's \X treats U+0E33/U+0EB3 (SpacingMark) and U+FF9E/U+FF9F (Extend) as extending the
      # preceding grapheme cluster even across ASCII, CJK, whitespace, and emoji. Split them out
      # before applying NFKC join rules so they only merge onto genuinely composable kana bases.
      NON_MARK_NFKC_SPECIAL = /[\u0E33\u0EB3\uFF9E\uFF9F]/
      NON_MARK_NFKC_SPLIT = /#{NON_MARK_NFKC_SPECIAL}|[^\u0E33\u0EB3\uFF9E\uFF9F]+/
      # NFKC-normalized bases that canonically compose with U+3099 (dakuten) / U+309A (handakuten).
      # Keeps halfwidth U+FF9E/U+FF9F joining only composable kana, while preventing non-mark
      # characters whose NFKC starts with a mark (U+0E33, U+0EB3, U+FF9E, U+FF9F) from merging
      # into preceding ASCII, CJK, or whitespace characters.
      DAKUTEN_BASES = [
        0x3046, 0x304B, 0x304D, 0x304F, 0x3051, 0x3053, 0x3055, 0x3057, 0x3059, 0x305B, 0x305D,
        0x305F, 0x3061, 0x3064, 0x3066, 0x3068, 0x306F, 0x3072, 0x3075, 0x3078, 0x307B, 0x309D,
        0x30A6, 0x30AB, 0x30AD, 0x30AF, 0x30B1, 0x30B3, 0x30B5, 0x30B7, 0x30B9, 0x30BB, 0x30BD,
        0x30BF, 0x30C1, 0x30C4, 0x30C6, 0x30C8, 0x30CF, 0x30D2, 0x30D5, 0x30D8, 0x30DB, 0x30EF,
        0x30F0, 0x30F1, 0x30F2, 0x30FD
      ].to_set.freeze
      HANDAKUTEN_BASES = [
        0x306F, 0x3072, 0x3075, 0x3078, 0x307B,
        0x30CF, 0x30D2, 0x30D5, 0x30D8, 0x30DB
      ].to_set.freeze

      def normalize_with_offsets(text)
        normalized = +""
        raw_starts = []
        raw_ends = []
        raw_index = 0
        groups = []

        text.scan(/\X/) do |raw_cluster|
          parts = if !raw_cluster.ascii_only? && raw_cluster.match?(NON_MARK_NFKC_SPECIAL)
            raw_cluster.scan(NON_MARK_NFKC_SPLIT)
          else
            [ raw_cluster ]
          end
          parts.each do |cluster|
            cluster_len = cluster.length
            cluster_nfkc = cluster.ascii_only? ? cluster : cluster.unicode_normalize(:nfkc)
            if !groups.empty? && nfkc_joins_previous?(groups.last[3], cluster, cluster_nfkc)
              prev = groups.last
              prev[0] << cluster
              prev[2] = raw_index + cluster_len
              prev[3] = composed_tail_ord(prev[3], cluster_nfkc)
            else
              tail_ord = cluster_nfkc.empty? ? nil : cluster_nfkc[-1].ord
              groups << [ cluster.dup, raw_index, raw_index + cluster_len, tail_ord ]
            end
            raw_index += cluster_len
          end
        end

        groups.each do |raw_chunk, start_offset, end_offset, _tail_ord|
          norm = raw_chunk.unicode_normalize(:nfkc).downcase
          norm.each_char do |norm_char|
            normalized << norm_char
            raw_starts << start_offset
            raw_ends << end_offset
          end
        end
        [ normalized, raw_starts, raw_ends ]
      end

      def nfkc_joins_previous?(prev_ord, cluster, cluster_nfkc)
        return true if COMBINING_MARK_START.match?(cluster)
        return false if prev_ord.nil? || cluster_nfkc.empty?

        curr_ord = cluster_nfkc[0].ord
        if curr_ord == 0x3099
          DAKUTEN_BASES.include?(prev_ord)
        elsif curr_ord == 0x309A
          HANDAKUTEN_BASES.include?(prev_ord)
        elsif (0x1100..0x1112).include?(prev_ord)
          (0x1161..0x1175).include?(curr_ord)
        elsif (0xAC00..0xD7A3).include?(prev_ord) && ((prev_ord - 0xAC00) % 28).zero?
          (0x11A8..0x11C2).include?(curr_ord)
        else
          false
        end
      end

      def composed_tail_ord(prev_ord, cluster_nfkc)
        return prev_ord if cluster_nfkc.empty?

        if cluster_nfkc.length == 1 && !prev_ord.nil?
          curr_ord = cluster_nfkc[0].ord
          if (0x1100..0x1112).include?(prev_ord) && (0x1161..0x1175).include?(curr_ord)
            return 0xAC00 + ((prev_ord - 0x1100) * 21 + (curr_ord - 0x1161)) * 28
          elsif (0xAC00..0xD7A3).include?(prev_ord) && ((prev_ord - 0xAC00) % 28).zero? && (0x11A8..0x11C2).include?(curr_ord)
            return prev_ord + (curr_ord - 0x11A7)
          end
        end
        cluster_nfkc[-1].ord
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
