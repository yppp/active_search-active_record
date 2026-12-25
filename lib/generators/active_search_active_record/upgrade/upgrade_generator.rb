require "rails/generators"
require "rails/generators/active_record"

module ActiveSearchActiveRecord
  module Generators
    class UpgradeGenerator < Rails::Generators::Base
      include ActiveRecord::Generators::Migration

      source_root File.expand_path("templates", __dir__)

      desc "Generates idempotent upgrade migrations for existing ActiveSearchActiveRecord installs."

      def write_migration
        migration_template "migration.rb.tt", "db/migrate/use_utf8mb4_bin_collation_for_active_search_ar_terms.rb"
        migration_template "upgrade_schema.rb.tt", "db/migrate/upgrade_active_search_active_record_schema.rb"
        migration_template "mysql_float_and_document_id.rb.tt",
          "db/migrate/upgrade_active_search_active_record_mysql_float_and_document_id.rb"
      end
    end
  end
end
