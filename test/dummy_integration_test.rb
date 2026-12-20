require "test_helper"
require "open3"
require "tmpdir"

class DummyIntegrationTest < ActiveSupport::TestCase
  ROOT = File.expand_path("dummy", __dir__)

  test "dummy Rails app indexes has_search records through search.yml" do
    output, status = Open3.capture2e(
      { "RAILS_ENV" => "test" },
      RbConfig.ruby, File.join(ROOT, "bin", "integration"),
      chdir: ROOT
    )

    assert status.success?, output
    assert_match(/dummy integration ok/, output)
  end

  test "install generator writes a migration in a real Rails app" do
    existing = Dir[File.join(ROOT, "db", "migrate", "*_create_active_search_active_record_tables.rb")]
    output, status = Open3.capture2e(
      { "RAILS_ENV" => "test" },
      RbConfig.ruby, File.join(ROOT, "bin", "rails"), "generate",
      "active_search_active_record:install", "--force",
      chdir: ROOT
    )

    assert status.success?, output
    migration = Dir[File.join(ROOT, "db", "migrate", "*_create_active_search_active_record_tables.rb")].last
    assert migration, output
    assert_match(/create_table :active_search_ar_documents/, File.read(migration))
    assert_match(/create_table :active_search_ar_field_values/, File.read(migration))
    assert_match(/limit: 16_777_215/, File.read(migration))
  ensure
    generated = Dir[File.join(ROOT, "db", "migrate", "*_create_active_search_active_record_tables.rb")]
    (generated - Array(existing)).each { |path| FileUtils.rm_f(path) }
  end

  test "upgrade generator writes idempotent upgrade migrations in a real Rails app" do
    existing_collation = Dir[File.join(ROOT, "db", "migrate", "*_use_utf8mb4_bin_collation_for_active_search_ar_terms.rb")]
    existing_schema = Dir[File.join(ROOT, "db", "migrate", "*_upgrade_active_search_active_record_schema.rb")]
    output, status = Open3.capture2e(
      { "RAILS_ENV" => "test" },
      RbConfig.ruby, File.join(ROOT, "bin", "rails"), "generate",
      "active_search_active_record:upgrade", "--force",
      chdir: ROOT
    )

    assert status.success?, output
    collation_migration = Dir[File.join(ROOT, "db", "migrate", "*_use_utf8mb4_bin_collation_for_active_search_ar_terms.rb")].last
    assert collation_migration, output
    content = File.read(collation_migration)
    assert_match(/class UseUtf8mb4BinCollationForActiveSearchArTerms/, content)
    assert_match(/utf8mb4_bin/, content)
    assert_match(/change_column :active_search_ar_terms, :term, :string/, content)

    schema_migration = Dir[File.join(ROOT, "db", "migrate", "*_upgrade_active_search_active_record_schema.rb")].last
    assert schema_migration, output
    schema_content = File.read(schema_migration)
    assert_match(/class UpgradeActiveSearchActiveRecordSchema/, schema_content)
    assert_match(/idx_active_search_ar_values_document_field/, schema_content)
    assert_match(/16_777_215/, schema_content)
  ensure
    (Dir[File.join(ROOT, "db", "migrate", "*_use_utf8mb4_bin_collation_for_active_search_ar_terms.rb")] - Array(existing_collation)).each { |path| FileUtils.rm_f(path) }
    (Dir[File.join(ROOT, "db", "migrate", "*_upgrade_active_search_active_record_schema.rb")] - Array(existing_schema)).each { |path| FileUtils.rm_f(path) }
  end
end
