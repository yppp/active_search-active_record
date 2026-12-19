require "active_support"
require "active_support/core_ext/string/output_safety"
require "active_record"
require "active_search"

require_relative "active_search_active_record/version"
require_relative "active_search_active_record/tokenizer"
require_relative "active_search_active_record/query_parser"
require_relative "active_search_active_record/models"
require_relative "active_search_active_record/adapter"

module ActiveSearchActiveRecord
  ADAPTER_NAME = :active_record
  ADAPTER_CLASS_NAME = "ActiveSearchActiveRecord::Adapter"

  def self.register!
    ActiveSearch.register_adapter ADAPTER_NAME, ADAPTER_CLASS_NAME
  end
end

ActiveSearchActiveRecord.register!

require_relative "active_search_active_record/railtie" if defined?(Rails::Railtie)
