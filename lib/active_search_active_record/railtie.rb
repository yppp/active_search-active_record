require "active_search"
require "active_support/core_ext/module/attribute_accessors"

module ActiveSearchActiveRecord
  class Railtie < Rails::Railtie
    initializer "active_search_active_record.register_adapter" do
      ActiveSearchActiveRecord.register!
    end
  end
end
