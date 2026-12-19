module ActiveSearchActiveRecord
  class QueryParser
    Clause = Data.define(:terms, :prefix, :phrase, :source)

    def parse(query)
      text = query.to_s
      clauses = []
      phrase_pattern = /"([^"]*)"/

      while (match = phrase_pattern.match(text))
        raw = match[1]
        units = ActiveSearchActiveRecord::Tokenizer.query_units(raw)
        clauses << Clause.new(terms: units.map { |unit| unit[:terms].first }, prefix: false, phrase: true, source: raw)
        text = text.sub(match[0], " ")
      end

      text.split(/\s+/).reject(&:empty?).each do |raw|
        if raw.end_with?("*")
          term = raw.delete_suffix("*").downcase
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
