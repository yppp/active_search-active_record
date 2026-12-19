require "rails/generators"
require "rails/generators/active_record"

module ActiveSearchActiveRecord
  module Generators
    class UpgradeGenerator < Rails::Generators::Base
      include ActiveRecord::Generators::Migration

      source_root File.expand_path("templates", __dir__)

      desc "Generates an idempotent upgrade migration to switch active_search_ar_terms.term to utf8mb4_bin on MySQL."

      def write_migration
        migration_template "migration.rb.tt", "db/migrate/use_utf8mb4_bin_collation_for_active_search_ar_terms.rb"
      end
    end
  end
end
