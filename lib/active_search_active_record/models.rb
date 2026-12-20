require "active_record"

module ActiveSearchActiveRecord
  module Models
    class Base < ActiveRecord::Base
      self.abstract_class = true
    end

    class Document < Base
      self.table_name = "active_search_ar_documents"
    end

    class Term < Base
      self.table_name = "active_search_ar_terms"
    end

    class Posting < Base
      self.table_name = "active_search_ar_postings"

      belongs_to :term, class_name: "ActiveSearchActiveRecord::Models::Term",
        foreign_key: :term_id
    end

    class FieldValue < Base
      self.table_name = "active_search_ar_field_values"
    end

    class IndexStat < Base
      self.table_name = "active_search_ar_index_stats"
    end
  end
end
