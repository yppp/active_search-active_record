module ActiveSearchActiveRecord
  class QueryParser
    Clause = Data.define(:terms, :prefix, :phrase, :source, :positions) do
      def initialize(terms:, prefix:, phrase:, source:, positions: nil)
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
            source: raw,
            positions: units.map { |unit| unit[:position] - base_position }
          )
        end
        " "
      end

      remaining.split(/\s+/).reject(&:empty?).each do |raw|
        if raw.end_with?("*")
          term = raw.delete_suffix("*").unicode_normalize(:nfkc).downcase
          clauses << Clause.new(terms: [ term ], prefix: true, phrase: false, source: raw) unless term.empty?
        else
          units = ActiveSearchActiveRecord::Tokenizer.query_units(raw)
          next if units.empty?
          clauses << Clause.new(terms: units.map { |unit| unit[:terms].first }, prefix: false, phrase: false, source: raw)
        end
      end

      clauses
    end
  end
end
