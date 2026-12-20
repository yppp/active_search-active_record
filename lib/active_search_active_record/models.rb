require "active_record"

module ActiveSearchActiveRecord
  module Models
    class Base < ActiveRecord::Base
      self.abstract_class = true
    end

    class Document < Base
      self.table_name = "active_search_ar_documents"

      has_many :postings, class_name: "ActiveSearchActiveRecord::Models::Posting",
        foreign_key: :document_row_id, dependent: :delete_all, inverse_of: :document
      has_many :field_values, class_name: "ActiveSearchActiveRecord::Models::FieldValue",
        foreign_key: :document_row_id, dependent: :delete_all, inverse_of: :document
    end

    class Term < Base
      self.table_name = "active_search_ar_terms"

      has_many :postings, class_name: "ActiveSearchActiveRecord::Models::Posting",
        foreign_key: :term_id, dependent: :delete_all, inverse_of: :term
    end

    class Posting < Base
      self.table_name = "active_search_ar_postings"

      belongs_to :document, class_name: "ActiveSearchActiveRecord::Models::Document",
        foreign_key: :document_row_id, inverse_of: :postings
      belongs_to :term, class_name: "ActiveSearchActiveRecord::Models::Term",
        foreign_key: :term_id, inverse_of: :postings
    end

    class FieldValue < Base
      self.table_name = "active_search_ar_field_values"

      belongs_to :document, class_name: "ActiveSearchActiveRecord::Models::Document",
        foreign_key: :document_row_id, inverse_of: :field_values

      def typed_value
        public_send("#{value_type}_value")
      end
    end

    class IndexStat < Base
      self.table_name = "active_search_ar_index_stats"
    end
  end
end
