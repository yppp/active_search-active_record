module ActiveSearchActiveRecord
  class Tokenizer
    Token = Data.define(:term, :position)

    CJK = /[\p{Hiragana}\p{Katakana}\p{Han}\p{Hangul}]/
    # Exclude CJK scripts and Japanese non-script letter/mark codepoints (e.g. U+30FC "ー",
    # combining dakuten/handakuten U+3099/U+309A, and iteration marks) so they do not become
    # standalone word tokens.
    NON_CJK_WORD_CHAR = /[\p{L}\p{M}\p{Nd}&&[^\p{Hiragana}\p{Katakana}\p{Han}\p{Hangul}\u3006\u302A-\u302D\u3031-\u3035\u303C\u3099\u309A\u30FC]]/
    WORD_RUN = /#{NON_CJK_WORD_CHAR}+(?:[._-]#{NON_CJK_WORD_CHAR}+)*/
    RUN_PATTERN = /(?<cjk>[\p{Hiragana}\p{Katakana}\p{Han}\p{Hangul}]+)|(?<word>#{WORD_RUN})/

    class << self
      def tokenize(text)
        new.tokenize(text)
      end

      def query_units(text)
        new.query_units(text)
      end

      def query_terms(text)
        new.query_units(text).flat_map { |unit| unit[:terms] }.uniq
      end

      def field_length(text)
        normalized = text.to_s.unicode_normalize(:nfkc).downcase
        normalized.scan(WORD_RUN).size + normalized.scan(CJK).size
      end
    end

    def tokenize(text)
      tokens = []
      position = 0

      scan_runs(normalize(text)) do |run, kind|
        case kind
        when :latin
          tokens << Token.new(term: run, position: position)
          position += 1
        when :cjk
          characters = run.each_char.to_a
          characters.each_with_index do |character, offset|
            tokens << Token.new(term: character, position: position + offset)
          end
          characters.each_cons(2).with_index do |(left, right), offset|
            tokens << Token.new(term: left + right, position: position + offset)
          end
          position += characters.length
        end
      end

      tokens
    end

    # Query units describe what a query asks for. A CJK run of one character uses its unigram;
    # a longer run uses only its bigrams. Positions refer to source character/word positions so a
    # quoted phrase can be checked for consecutiveness in one field.
    def query_units(text)
      units = []
      position = 0

      scan_runs(normalize(text)) do |run, kind|
        if kind == :latin
          units << { terms: [ run ], position: position, kind: :word }
          position += 1
        else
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

    private

    def normalize(text)
      text.to_s.unicode_normalize(:nfkc).downcase
    end

    def scan_runs(text)
      text.scan(RUN_PATTERN) do |cjk, latin|
        if cjk
          yield cjk, :cjk
        else
          yield latin, :latin
        end
      end
    end
  end
end
