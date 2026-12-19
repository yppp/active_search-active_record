require "active_search"

module ActiveSearchActiveRecord
  class Railtie < Rails::Railtie
    initializer "active_search_active_record.register_adapter" do
      ActiveSearchActiveRecord.register!
    end
  end
end
