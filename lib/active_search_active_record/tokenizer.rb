module ActiveSearchActiveRecord
  class Tokenizer
    Token = Data.define(:term, :position, :kind, :length)

    CJK = /[\p{Hiragana}\p{Katakana}\p{Han}\p{Hangul}]/
    LATIN_OR_DIGIT = /[\p{Latin}\p{Nd}]/
    LATIN_RUN = /[\p{Latin}\p{Nd}]+(?:[._-][\p{Latin}\p{Nd}]+)*/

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
        normalized.scan(LATIN_RUN).size + normalized.scan(CJK).size
      end
    end

    def tokenize(text)
      tokens = []
      position = 0

      scan_runs(normalize(text)) do |run, kind|
        case kind
        when :latin
          tokens << Token.new(term: run, position: position, kind: :latin, length: 1)
          position += 1
        when :cjk
          characters = run.each_char.to_a
          characters.each_with_index do |character, offset|
            tokens << Token.new(term: character, position: position + offset, kind: :cjk_unigram, length: 1)
          end
          characters.each_cons(2).with_index do |(left, right), offset|
            tokens << Token.new(term: left + right, position: position + offset, kind: :cjk_bigram, length: 2)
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
      position = 0

      while position < text.length
        if text[position].match?(CJK)
          start = position
          position += 1 while position < text.length && text[position].match?(CJK)
          yield text[start...position], :cjk
        elsif text[position].match?(LATIN_OR_DIGIT)
          match = text.match(LATIN_RUN, position)
          yield match[0], :latin
          position = match.end(0)
        else
          position += 1
        end
      end
    end
  end
end
