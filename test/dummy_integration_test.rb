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
  ensure
    generated = Dir[File.join(ROOT, "db", "migrate", "*_create_active_search_active_record_tables.rb")]
    (generated - Array(existing)).each { |path| FileUtils.rm_f(path) }
  end
end
