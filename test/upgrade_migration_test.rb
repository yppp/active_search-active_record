require "test_helper"

class UpgradeMigrationTest < ActiveSearchActiveRecordTest
  TEMPLATE_PATH = File.expand_path(
    "../lib/generators/active_search_active_record/upgrade/templates/migration.rb.tt",
    __dir__
  )

  def setup
    super
    @index = define_index(:upgrade_articles) do
      text :title
      text :content
    end
    @adapter = ActiveSearchActiveRecord::Adapter.new
    @migration_class = load_upgrade_migration_class
  end

  test "upgrade migration fixes old MySQL collation idempotently and is a no-op elsewhere" do
    connection = ActiveRecord::Base.connection

    if connection.adapter_name.match?(/mysql/i)
      verify_mysql_upgrade(connection)
    else
      verify_non_mysql_noop(connection)
    end
  end

  private

  def load_upgrade_migration_class
    unless defined?(UseUtf8mb4BinCollationForActiveSearchArTerms)
      TOPLEVEL_BINDING.eval(File.read(TEMPLATE_PATH), TEMPLATE_PATH)
    end
    UseUtf8mb4BinCollationForActiveSearchArTerms
  end

  def run_migration(direction)
    previous_verbose = ActiveRecord::Migration.verbose
    ActiveRecord::Migration.verbose = false
    @migration_class.new.migrate(direction)
  ensure
    ActiveRecord::Migration.verbose = previous_verbose
  end

  def term_column(connection)
    connection.columns(:active_search_ar_terms).find { |col| col.name == "term" }
  end

  def verify_mysql_upgrade(connection)
    connection.change_column :active_search_ar_terms, :term, :string,
      null: false, limit: term_column(connection).limit, collation: "utf8mb4_0900_ai_ci"
    connection.schema_cache.clear!
    assert_equal "utf8mb4_0900_ai_ci", term_column(connection).collation

    # Confirm the legacy collation actually triggers collisions before upgrade.
    @adapter.add(@index, document(id: "old-1", data: { title: "か", content: "café" }, definition: @index.definition))
    assert_raises(KeyError) do
      @adapter.add(@index, document(id: "old-2", data: { title: "が", content: "cafe" }, definition: @index.definition))
    end

    # First run upgrades the collation.
    run_migration(:up)
    connection.schema_cache.clear!
    upgraded = term_column(connection)
    assert_equal "utf8mb4_bin", upgraded.collation
    assert_equal false, upgraded.null

    # Second run is a clean idempotent no-op.
    run_migration(:up)
    connection.schema_cache.clear!
    assert_equal "utf8mb4_bin", term_column(connection).collation

    # Unique index on (index_name, term) remains intact.
    unique_index = connection.indexes(:active_search_ar_terms).find do |idx|
      idx.unique && idx.columns == %w[index_name term]
    end
    assert unique_index, "Expected unique index on active_search_ar_terms(index_name, term) after upgrade"

    # Colliding Japanese and accented terms now index and search distinctly.
    @adapter.add(@index, document(id: "new-1", data: { title: "か", content: "café" }, definition: @index.definition))
    @adapter.add(@index, document(id: "new-2", data: { title: "が", content: "cafe" }, definition: @index.definition))

    assert_equal %w[new-1 old-1], @adapter.search(@index, ActiveSearch::QueryContext.new(query: "か"))[:results].map { |row| row[:id] }.sort
    assert_equal [ "new-2" ], @adapter.search(@index, ActiveSearch::QueryContext.new(query: "が"))[:results].map { |row| row[:id] }
    assert_equal %w[new-1 old-1], @adapter.search(@index, ActiveSearch::QueryContext.new(query: "café"))[:results].map { |row| row[:id] }.sort
    assert_equal [ "new-2" ], @adapter.search(@index, ActiveSearch::QueryContext.new(query: "cafe"))[:results].map { |row| row[:id] }

    # Rollback on MySQL refuses silently losing binary collation safety.
    assert_raises(ActiveRecord::IrreversibleMigration) { run_migration(:down) }
  ensure
    connection.change_column :active_search_ar_terms, :term, :string,
      null: false, limit: term_column(connection)&.limit, collation: "utf8mb4_bin"
    connection.schema_cache.clear!
  end

  def verify_non_mysql_noop(connection)
    before = term_column(connection)
    run_migration(:up)
    connection.schema_cache.clear!
    after_up = term_column(connection)

    assert_equal before.type, after_up.type
    assert_equal before.null, after_up.null
    if before.limit.nil?
      assert_nil after_up.limit
    else
      assert_equal before.limit, after_up.limit
    end
    if before.collation.nil?
      assert_nil after_up.collation
    else
      assert_equal before.collation, after_up.collation
    end

    run_migration(:down)
    connection.schema_cache.clear!
    after_down = term_column(connection)
    if before.collation.nil?
      assert_nil after_down.collation
    else
      assert_equal before.collation, after_down.collation
    end
  end
end
