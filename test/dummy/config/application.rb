require_relative "boot"

require "rails"
require "active_model/railtie"
require "active_job/railtie"
require "active_record/railtie"
require "rails/test_unit/railtie"
require "active_search"
require "active_search_active_record"

module Dummy
  class Application < Rails::Application
    config.load_defaults 8.1
    config.eager_load = false
    config.active_job.queue_adapter = :inline
    config.active_support.deprecation = :stderr
  end
end
