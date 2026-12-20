module ActiveSearchActiveRecord
  class Tokenizer
    Token = Data.define(:term, :position)

    CJK = /[\p{Hiragana}\p{Katakana}\p{Han}\p{Hangul}]/
    VARIATION_SELECTOR = /[\uFE00-\uFE0F\u{E0100}-\u{E01EF}]/
    # Exclude CJK scripts and Japanese non-script letter/mark codepoints (e.g. U+30FC "ー",
    # combining dakuten/handakuten U+3099/U+309A, and iteration marks) so they do not become
    # standalone word tokens. Combining marks only join a token when attached to a base
    # character; variation selectors are stripped inside non-emoji CJK runs and excluded from
    # non-CJK words (emoji clusters preserve their variation selectors separately).
    NON_CJK_BASE_CHAR = /[\p{L}\p{Nd}&&[^\p{Hiragana}\p{Katakana}\p{Han}\p{Hangul}\u3006\u3031-\u3035\u303C\u30FC]]/
    NON_CJK_MARK = /[\p{M}&&[^\u302A-\u302D\u3099\u309A\uFE00-\uFE0F\u{E0100}-\u{E01EF}]]/
    NON_CJK_WORD_CHAR = /#{NON_CJK_BASE_CHAR}#{NON_CJK_MARK}*/
    CJK_RUN = /#{CJK}(?:#{VARIATION_SELECTOR}*#{CJK})*/
    WORD_RUN = /#{NON_CJK_WORD_CHAR}+(?:[._-]#{NON_CJK_WORD_CHAR}+)*/
    RUN_PATTERN = /(?<cjk>#{CJK_RUN})|(?<word>#{WORD_RUN})/
    EMOJI_PICTOGRAPHIC = /\p{Extended_Pictographic}/
    EMOJI_PROPERTY = /\p{Emoji}/
    EMOJI_FLAG = /\A\p{Regional_Indicator}{2}\z/
    EMOJI_KEYCAP = /\A[0-9#*]\uFE0F?\u20E3\z/

    class << self
      def tokenize(text)
        new.tokenize(text)
      end

      def tokenize_elements(elements)
        tokenizer = new
        tokens = []
        offset = 0
        elements.each do |element|
          next unless element.is_a?(String)

          element_tokens, end_position = tokenizer.tokenize_from(element, offset: offset)
          tokens.concat(element_tokens)
          offset = end_position + 1
        end
        tokens
      end

      def query_units(text)
        new.query_units(text)
      end

      def query_terms(text)
        new.query_units(text).flat_map { |unit| unit[:terms] }.uniq
      end

      def field_length(text)
        length = 0
        new.scan_runs_with_offsets(text.to_s.unicode_normalize(:nfkc).downcase) do |run, kind, _start, _finish|
          length += kind == :cjk ? run.length : 1
        end
        length
      end

      def emoji_cluster?(cluster)
        return false if cluster.empty? || cluster.ascii_only?

        (EMOJI_PICTOGRAPHIC.match?(cluster) && EMOJI_PROPERTY.match?(cluster)) ||
          EMOJI_FLAG.match?(cluster) ||
          EMOJI_KEYCAP.match?(cluster)
      end

      def scan_runs_with_offsets(text, &block)
        new.scan_runs_with_offsets(text, &block)
      end
    end

    def tokenize(text)
      tokenize_from(text, offset: 0).first
    end

    def tokenize_from(text, offset: 0)
      tokens = []
      position = offset

      scan_runs_with_offsets(normalize(text)) do |run, kind, _start, _finish|
        case kind
        when :latin, :emoji
          tokens << Token.new(term: run, position: position)
          position += 1
        when :cjk
          characters = run.each_char.to_a
          characters.each_with_index do |character, char_offset|
            tokens << Token.new(term: character, position: position + char_offset)
          end
          characters.each_cons(2).with_index do |(left, right), char_offset|
            tokens << Token.new(term: left + right, position: position + char_offset)
          end
          position += characters.length
        end
      end

      [ tokens, position ]
    end

    # Query units describe what a query asks for. A CJK run of one character uses its unigram;
    # a longer run uses only its bigrams. Emoji grapheme clusters are exact single-position units.
    # Positions refer to source character/word/emoji positions so a quoted phrase can be checked
    # for consecutiveness in one field.
    def query_units(text)
      units = []
      position = 0

      scan_runs_with_offsets(normalize(text)) do |run, kind, _start, _finish|
        case kind
        when :latin
          units << { terms: [ run ], position: position, kind: :word }
          position += 1
        when :emoji
          units << { terms: [ run ], position: position, kind: :emoji }
          position += 1
        when :cjk
          characters = run.each_char.to_a
          if characters.length == 1
            units << { terms: [ characters.first ], position: position, kind: :cjk }
          else
            characters.each_cons(2).with_index do |(left, right), offset|
              units << { terms: [ left + right ], position: position + offset, kind: :cjk }
            end
          end
          position += characters.length
        end
      end

      units
    end

    def scan_runs_with_offsets(text)
      if text.ascii_only?
        text.scan(WORD_RUN) do
          match_start, match_end = Regexp.last_match.offset(0)
          yield Regexp.last_match[0], :latin, match_start, match_end
        end
        return
      end

      buffer = +""
      buffer_start = 0
      char_index = 0

      text.scan(/\X/) do |cluster|
        if self.class.emoji_cluster?(cluster)
          unless buffer.empty?
            flush_non_emoji_buffer(buffer, buffer_start) { |run, kind, s, e| yield run, kind, s, e }
            buffer.clear
          end
          yield cluster, :emoji, char_index, char_index + cluster.length
        else
          buffer_start = char_index if buffer.empty?
          buffer << cluster
        end
        char_index += cluster.length
      end

      return if buffer.empty?

      flush_non_emoji_buffer(buffer, buffer_start) { |run, kind, s, e| yield run, kind, s, e }
    end

    private

    def normalize(text)
      text.to_s.unicode_normalize(:nfkc).downcase
    end

    def flush_non_emoji_buffer(buffer, buffer_start)
      buffer.scan(RUN_PATTERN) do |cjk, latin|
        match_start, match_end = Regexp.last_match.offset(0)
        if cjk
          cleaned = cjk.match?(VARIATION_SELECTOR) ? cjk.gsub(VARIATION_SELECTOR, "") : cjk
          yield cleaned, :cjk, buffer_start + match_start, buffer_start + match_end
        else
          yield latin, :latin, buffer_start + match_start, buffer_start + match_end
        end
      end
    end
  end
end
