module ActiveSearchActiveRecord
  class QueryParser
    Clause = Data.define(:terms, :prefix, :phrase, :positions) do
      def initialize(terms:, prefix:, phrase:, positions: nil)
        super
      end
    end

    PHRASE_PATTERN = /"([^"]*)"/

    def parse(query)
      text = query.to_s
      clauses = []

      remaining = text.gsub(PHRASE_PATTERN) do
        raw = Regexp.last_match(1)
        units = ActiveSearchActiveRecord::Tokenizer.query_units(raw)
        unless units.empty?
          base_position = units.first[:position]
          clauses << Clause.new(
            terms: units.map { |unit| unit[:terms].first },
            prefix: false,
            phrase: true,
            positions: units.map { |unit| unit[:position] - base_position }
          )
        end
        " "
      end

      remaining.split(/[[:space:]]+/).reject(&:empty?).each do |raw|
        if raw.end_with?("*")
          stripped = raw.sub(/\*+\z/, "")
          units = ActiveSearchActiveRecord::Tokenizer.query_units(stripped)
          next if units.empty?

          normalized = stripped.unicode_normalize(:nfkc).downcase
          ends_with_token = units.last[:kind] != :emoji &&
            normalized.match?(/(?:#{Tokenizer::CJK}#{Tokenizer::VARIATION_SELECTOR}*|#{Tokenizer::NON_CJK_WORD_CHAR})\z/)
          clauses << Clause.new(
            terms: units.map { |unit| unit[:terms].first },
            prefix: ends_with_token,
            phrase: false
          )
        else
          units = ActiveSearchActiveRecord::Tokenizer.query_units(raw)
          next if units.empty?
          clauses << Clause.new(terms: units.map { |unit| unit[:terms].first }, prefix: false, phrase: false)
        end
      end

      clauses
    end
  end
end
