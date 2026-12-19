require "rails/generators"
require "rails/generators/active_record"

module ActiveSearchActiveRecord
  module Generators
    class InstallGenerator < Rails::Generators::Base
      include ActiveRecord::Generators::Migration

      source_root File.expand_path("templates", __dir__)

      desc "Creates the Active Record tables used by ActiveSearchActiveRecord."

      def write_migration
        migration_template "migration.rb.tt", "db/migrate/create_active_search_active_record_tables.rb"
      end
    end
  end
end
