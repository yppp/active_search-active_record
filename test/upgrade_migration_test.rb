require "test_helper"

class UpgradeMigrationTest < ActiveSearchActiveRecordTest
  TEMPLATE_PATH = File.expand_path(
    "../lib/generators/active_search_active_record/upgrade/templates/migration.rb.tt",
    __dir__
  )
  SCHEMA_TEMPLATE_PATH = File.expand_path(
    "../lib/generators/active_search_active_record/upgrade/templates/upgrade_schema.rb.tt",
    __dir__
  )
  MYSQL_FLOAT_DOC_ID_TEMPLATE_PATH = File.expand_path(
    "../lib/generators/active_search_active_record/upgrade/templates/mysql_float_and_document_id.rb.tt",
    __dir__
  )
  INSTALL_TEMPLATE_PATH = File.expand_path(
    "../lib/generators/active_search_active_record/install/templates/migration.rb.tt",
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

  test "schema upgrade migration replaces legacy field_values indexes idempotently" do
    connection = ActiveRecord::Base.connection
    schema_migration = load_schema_upgrade_migration_class

    if connection.index_exists?(:active_search_ar_field_values, name: "idx_active_search_ar_values_document_field")
      connection.remove_index :active_search_ar_field_values, name: "idx_active_search_ar_values_document_field"
    end
    schema_migration::LEGACY_FIELD_VALUE_INDEXES.zip(schema_migration::LEGACY_FIELD_VALUE_INDEX_NAMES).each do |cols, name|
      connection.add_index :active_search_ar_field_values, cols, name: name unless connection.index_exists?(:active_search_ar_field_values, name: name)
    end
    connection.schema_cache.clear!

    run_migration(:up, schema_migration)
    connection.schema_cache.clear!
    indexes = connection.indexes(:active_search_ar_field_values)
    assert_equal [ %w[document_row_id field] ], indexes.map(&:columns)

    # Idempotent second run.
    run_migration(:up, schema_migration)
    connection.schema_cache.clear!
    assert_equal [ %w[document_row_id field] ], connection.indexes(:active_search_ar_field_values).map(&:columns)

    # Rollback restores legacy indexes and drops the new one.
    run_migration(:down, schema_migration)
    connection.schema_cache.clear!
    restored = connection.indexes(:active_search_ar_field_values).map(&:columns)
    refute_includes restored, %w[document_row_id field]
    assert_equal 6, restored.length

    # Re-apply so the shared test schema stays upgraded.
    run_migration(:up, schema_migration)
    connection.schema_cache.clear!
    assert_equal [ %w[document_row_id field] ], connection.indexes(:active_search_ar_field_values).map(&:columns)
  ensure
    unless connection.indexes(:active_search_ar_field_values).any? { |idx| idx.columns == %w[document_row_id field] }
      connection.add_index :active_search_ar_field_values, [ :document_row_id, :field ],
        name: "idx_active_search_ar_values_document_field"
    end
    schema_migration::LEGACY_FIELD_VALUE_INDEX_NAMES.each do |name|
      connection.remove_index :active_search_ar_field_values, name: name if connection.index_exists?(:active_search_ar_field_values, name: name)
    end
    connection.schema_cache.clear!
  end

  test "schema upgrade migration creates and backfills index_stats idempotently" do
    connection = ActiveRecord::Base.connection
    schema_migration = load_schema_upgrade_migration_class

    run_migration(:down, schema_migration)
    connection.schema_cache.clear!
    refute connection.table_exists?(:active_search_ar_index_stats)

    now = Time.current
    ActiveSearchActiveRecord::Models::Document.insert_all!([
      { index_name: "alpha", document_id: "1", fields_json: "{}", field_lengths_json: '{"title":2,"content":5}', created_at: now, updated_at: now },
      { index_name: "alpha", document_id: "2", fields_json: "{}", field_lengths_json: '{"title":4}', created_at: now, updated_at: now },
      { index_name: "alpha", document_id: "3", fields_json: "{}", field_lengths_json: nil, created_at: now, updated_at: now },
      { index_name: "beta", document_id: "1", fields_json: "{}", field_lengths_json: '{"body":7}', created_at: now, updated_at: now }
    ])

    run_migration(:up, schema_migration)
    connection.schema_cache.clear!
    assert connection.table_exists?(:active_search_ar_index_stats)

    stats = ActiveSearchActiveRecord::Models::IndexStat.pluck(:index_name, :field, :document_count, :length_sum)
      .to_h { |idx, field, count, sum| [ [ idx, field ], [ count, sum ] ] }
    assert_equal [ 3, 0 ], stats[ [ "alpha", "" ] ]
    assert_equal [ 2, 6 ], stats[ [ "alpha", "title" ] ]
    assert_equal [ 1, 5 ], stats[ [ "alpha", "content" ] ]
    assert_equal [ 1, 0 ], stats[ [ "beta", "" ] ]
    assert_equal [ 1, 7 ], stats[ [ "beta", "body" ] ]

    # NULL field_lengths_json rows are normalized to "{}".
    assert_equal "{}", ActiveSearchActiveRecord::Models::Document.find_by!(index_name: "alpha", document_id: "3").field_lengths_json

    # Idempotent second run does not double-count.
    run_migration(:up, schema_migration)
    stats_again = ActiveSearchActiveRecord::Models::IndexStat.pluck(:index_name, :field, :document_count, :length_sum)
      .to_h { |idx, field, count, sum| [ [ idx, field ], [ count, sum ] ] }
    assert_equal stats, stats_again
  ensure
    run_migration(:up, schema_migration) unless connection.table_exists?(:active_search_ar_index_stats)
    unless connection.indexes(:active_search_ar_field_values).any? { |idx| idx.columns == %w[document_row_id field] }
      connection.add_index :active_search_ar_field_values, [ :document_row_id, :field ],
        name: "idx_active_search_ar_values_document_field"
    end
    schema_migration::LEGACY_FIELD_VALUE_INDEX_NAMES.each do |name|
      connection.remove_index :active_search_ar_field_values, name: name if connection.index_exists?(:active_search_ar_field_values, name: name)
    end
    connection.schema_cache.clear!
  end

  test "schema upgrade migration widens MySQL text columns to MEDIUMTEXT idempotently and is a no-op elsewhere" do
    connection = ActiveRecord::Base.connection
    schema_migration = load_schema_upgrade_migration_class

    if connection.adapter_name.match?(/mysql/i)
      verify_mysql_mediumtext_upgrade(connection, schema_migration)
    else
      verify_non_mysql_text_noop(connection, schema_migration)
    end
  end

  class SecondaryBackfillTestRecord < ActiveRecord::Base
    self.abstract_class = true
  end

  test "backfill_index_stats writes to the migration connection rather than the primary database" do
    skip "SQLite multi-DB backfill test" unless ActiveRecord::Base.connection.adapter_name.match?(/sqlite/i)

    require "tmpdir"
    schema_migration = load_schema_upgrade_migration_class
    tmpdir = Dir.mktmpdir("asar-multidb-backfill")
    pool_config = SecondaryBackfillTestRecord.establish_connection(
      adapter: "sqlite3",
      database: File.join(tmpdir, "search.sqlite3")
    )
    secondary_conn = SecondaryBackfillTestRecord.connection

    secondary_conn.create_table :active_search_ar_documents do |t|
      t.string :index_name, null: false
      t.string :document_id, null: false
      t.text :fields_json
      t.text :field_lengths_json
      t.timestamps
    end
    secondary_conn.create_table :active_search_ar_index_stats do |t|
      t.string :index_name, null: false
      t.string :field, null: false
      t.bigint :document_count, null: false, default: 0
      t.bigint :length_sum, null: false, default: 0
    end
    secondary_conn.add_index :active_search_ar_index_stats, [ :index_name, :field ], unique: true

    now = secondary_conn.quote(Time.current.utc.to_s)
    secondary_conn.execute(
      "INSERT INTO active_search_ar_documents (index_name, document_id, fields_json, field_lengths_json, created_at, updated_at) " \
      "VALUES ('sec', '1', '{}', '{\"title\":3}', #{now}, #{now})"
    )

    migration = schema_migration.new
    migration.define_singleton_method(:connection) { secondary_conn }
    migration.send(:backfill_index_stats)

    # Primary DB must stay completely untouched.
    assert_equal 0, ActiveSearchActiveRecord::Models::IndexStat.count

    # Secondary DB must contain the backfilled stats.
    stats = secondary_conn.select_rows("SELECT index_name, field, document_count, length_sum FROM active_search_ar_index_stats")
      .to_h { |idx, field, count, sum| [ [ idx, field ], [ count, sum ] ] }
    assert_equal [ 1, 0 ], stats[[ "sec", "" ]]
    assert_equal [ 1, 3 ], stats[[ "sec", "title" ]]
  ensure
    SecondaryBackfillTestRecord.remove_connection if pool_config
    FileUtils.remove_entry(tmpdir) if tmpdir && File.exist?(tmpdir)
  end

  test "downgrade_mysql_text_columns validates all columns before running any change_column DDL" do
    schema_migration = load_schema_upgrade_migration_class
    col_struct = Struct.new(:name, :limit, :null)
    change_calls = []

    fake_conn = Object.new
    fake_conn.define_singleton_method(:adapter_name) { "Mysql2" }
    fake_conn.define_singleton_method(:table_exists?) { |_table| true }
    fake_conn.define_singleton_method(:data_source_exists?) { |_table| true }
    fake_conn.define_singleton_method(:quote_table_name) { |name| "`#{name}`" }
    fake_conn.define_singleton_method(:quote_column_name) { |name| "`#{name}`" }
    fake_conn.define_singleton_method(:columns) do |table|
      case table
      when :active_search_ar_documents
        [
          col_struct.new("fields_json", schema_migration::MEDIUMTEXT_LIMIT, true),
          col_struct.new("field_lengths_json", schema_migration::MEDIUMTEXT_LIMIT, true)
        ]
      when :active_search_ar_postings
        [ col_struct.new("positions_json", schema_migration::MEDIUMTEXT_LIMIT, true) ]
      else
        []
      end
    end
    fake_conn.define_singleton_method(:select_value) do |sql|
      sql.include?("positions_json") ? schema_migration::TEXT_LIMIT + 1 : 100
    end
    fake_conn.define_singleton_method(:change_column) do |*args, **kwargs|
      change_calls << [ args, kwargs ]
    end

    migration = schema_migration.new
    migration.define_singleton_method(:connection) { fake_conn }
    migration.define_singleton_method(:table_exists?) { |_table| true }
    migration.define_singleton_method(:change_column) { |*args, **kwargs| change_calls << [ args, kwargs ] }

    assert_raises(ActiveRecord::IrreversibleMigration) { migration.send(:downgrade_mysql_text_columns) }
    assert_empty change_calls, "Expected no change_column DDL before all columns pass OCTET_LENGTH check"
  end

  test "install and upgrade generators configure MySQL double float_value and utf8mb4_bin document_id (S1, S2)" do
    install_source = File.read(INSTALL_TEMPLATE_PATH)
    assert_includes install_source, "float_options = mysql ? { limit: 53 } : {}"
    assert_includes install_source, "t.float :float_value, **float_options"
    assert_includes install_source, 'document_id_options[:collation] = "utf8mb4_bin" if mysql'
    assert_includes install_source, "t.string :document_id, **document_id_options"

    require "tmpdir"
    require "generators/active_search_active_record/install/install_generator"
    require "generators/active_search_active_record/upgrade/upgrade_generator"
    Dir.mktmpdir("asar-gen-test") do |tmpdir|
      ActiveSearchActiveRecord::Generators::InstallGenerator.start([], destination_root: tmpdir, quiet: true)
      install_files = Dir.glob(File.join(tmpdir, "db/migrate/*create_active_search_active_record_tables.rb"))
      assert_equal 1, install_files.length
      generated_install = File.read(install_files.first)
      assert_includes generated_install, "limit: 53"
      assert_includes generated_install, 'collation] = "utf8mb4_bin"'

      ActiveSearchActiveRecord::Generators::UpgradeGenerator.start([], destination_root: tmpdir, quiet: true)
      upgrade_files = Dir.glob(File.join(tmpdir, "db/migrate/*upgrade_active_search_active_record_mysql_float_and_document_id.rb"))
      assert_equal 1, upgrade_files.length
      generated_upgrade = File.read(upgrade_files.first)
      assert_includes generated_upgrade, "FLOAT_DOUBLE_LIMIT = 53"
      assert_includes generated_upgrade, 'TARGET_COLLATION = "utf8mb4_bin"'
    end
  end

  test "mysql float and document_id upgrade migration converts MySQL columns idempotently and is a no-op elsewhere (S1, S2)" do
    connection = ActiveRecord::Base.connection
    migration_class = load_mysql_float_doc_id_migration_class

    if connection.adapter_name.match?(/mysql/i)
      verify_mysql_float_and_doc_id_upgrade(connection, migration_class)
    else
      before_doc_id = connection.columns(:active_search_ar_documents).find { |col| col.name == "document_id" }
      before_float = connection.columns(:active_search_ar_field_values).find { |col| col.name == "float_value" }

      run_migration(:up, migration_class)
      run_migration(:down, migration_class)
      connection.schema_cache.clear!

      after_doc_id = connection.columns(:active_search_ar_documents).find { |col| col.name == "document_id" }
      after_float = connection.columns(:active_search_ar_field_values).find { |col| col.name == "float_value" }
      assert_equal before_doc_id.type, after_doc_id.type
      if before_doc_id.collation.nil?
        assert_nil after_doc_id.collation
      else
        assert_equal before_doc_id.collation, after_doc_id.collation
      end
      assert_equal before_float.type, after_float.type
      if before_float.limit.nil?
        assert_nil after_float.limit
      else
        assert_equal before_float.limit, after_float.limit
      end
    end
  end

  test "mysql float and document_id upgrade migration emits expected MySQL change_column calls idempotently (S1, S2)" do
    migration_class = load_mysql_float_doc_id_migration_class
    col_struct = Struct.new(:name, :limit, :null, :collation, :sql_type)
    change_calls = []
    state = {
      document_id: col_struct.new("document_id", 255, false, "utf8mb4_0900_ai_ci", "varchar(255)"),
      float_value: col_struct.new("float_value", 24, true, nil, "float")
    }

    fake_conn = Object.new
    fake_conn.define_singleton_method(:adapter_name) { "Mysql2" }
    fake_conn.define_singleton_method(:table_exists?) { |_table| true }
    fake_conn.define_singleton_method(:data_source_exists?) { |_table| true }
    fake_conn.define_singleton_method(:columns) do |table|
      case table
      when :active_search_ar_documents then [ state[:document_id] ]
      when :active_search_ar_field_values then [ state[:float_value] ]
      else []
      end
    end

    migration = migration_class.new
    migration.define_singleton_method(:connection) { fake_conn }
    migration.define_singleton_method(:table_exists?) { |_table| true }
    migration.define_singleton_method(:change_column) do |table, column, type, **opts|
      change_calls << [ table, column, type, opts ]
      if table == :active_search_ar_documents && column == :document_id
        state[:document_id] = col_struct.new("document_id", opts[:limit], opts[:null], opts[:collation], "varchar(#{opts[:limit]})")
      elsif table == :active_search_ar_field_values && column == :float_value
        state[:float_value] = col_struct.new("float_value", opts[:limit], opts[:null], nil, "double")
      end
    end

    migration.up
    assert_equal [
      [ :active_search_ar_documents, :document_id, :string, { null: false, collation: "utf8mb4_bin", limit: 255 } ],
      [ :active_search_ar_field_values, :float_value, :float, { limit: 53, null: true } ]
    ], change_calls

    # Second run is a clean idempotent no-op.
    change_calls.clear
    migration.up
    assert_empty change_calls

    # Also skip if sql_type is already double even when limit is nil.
    state[:float_value] = col_struct.new("float_value", nil, true, nil, "double")
    migration.up
    assert_empty change_calls

    # Down is irreversible on MySQL.
    assert_raises(ActiveRecord::IrreversibleMigration) { migration.down }
  end

  private

  def column_for(connection, table, column)
    connection.columns(table).find { |col| col.name == column.to_s }
  end

  def verify_mysql_mediumtext_upgrade(connection, schema_migration)
    targets = schema_migration::MEDIUMTEXT_COLUMNS
    targets.each do |table, column|
      col = column_for(connection, table, column)
      connection.change_column table, column, :text, limit: schema_migration::TEXT_LIMIT, null: col.null
    end
    connection.schema_cache.clear!

    targets.each do |table, column|
      assert_equal schema_migration::TEXT_LIMIT, column_for(connection, table, column).limit
    end

    # Confirm a >64 KB document (both fields_json and positions_json) fails on plain TEXT under MySQL strict mode.
    large_content = ("alpha " * 13_500).strip
    assert_raises(ActiveSearch::AdapterError) do
      @adapter.add(@index, document(id: "big-fail", data: { title: "Large", content: large_content }, definition: @index.definition))
    end

    run_migration(:up, schema_migration)
    connection.schema_cache.clear!
    targets.each do |table, column|
      assert_equal schema_migration::MEDIUMTEXT_LIMIT, column_for(connection, table, column).limit
    end

    # Idempotent second run.
    run_migration(:up, schema_migration)
    connection.schema_cache.clear!
    targets.each do |table, column|
      assert_equal schema_migration::MEDIUMTEXT_LIMIT, column_for(connection, table, column).limit
    end

    # A >64 KB document now indexes and searches cleanly.
    @adapter.add(@index, document(id: "big-ok", data: { title: "Large", content: large_content }, definition: @index.definition))
    assert_equal [ "big-ok" ], @adapter.search(@index, ActiveSearch::QueryContext.new(query: "large"))[:results].map { |row| row[:id] }

    # Rollback refuses to shrink while a row exceeds 64 KB.
    assert_raises(ActiveRecord::IrreversibleMigration) { run_migration(:down, schema_migration) }

    # Once oversized rows are gone, rollback reverts back to TEXT cleanly.
    @adapter.remove(@index, "big-ok")
    run_migration(:down, schema_migration)
    connection.schema_cache.clear!
    targets.each do |table, column|
      assert_equal schema_migration::TEXT_LIMIT, column_for(connection, table, column).limit
    end

    run_migration(:up, schema_migration)
    connection.schema_cache.clear!
    targets.each do |table, column|
      assert_equal schema_migration::MEDIUMTEXT_LIMIT, column_for(connection, table, column).limit
    end
  ensure
    targets.each do |table, column|
      col = column_for(connection, table, column)
      if col && col.limit != schema_migration::MEDIUMTEXT_LIMIT
        connection.change_column table, column, :text, limit: schema_migration::MEDIUMTEXT_LIMIT, null: col.null
      end
    end
    connection.schema_cache.clear!
  end

  def verify_non_mysql_text_noop(connection, schema_migration)
    targets = schema_migration::MEDIUMTEXT_COLUMNS
    before = targets.to_h { |table, col| [ [ table, col ], column_for(connection, table, col) ] }

    run_migration(:up, schema_migration)
    connection.schema_cache.clear!
    targets.each do |table, col|
      after_up = column_for(connection, table, col)
      assert_equal before[[ table, col ]].type, after_up.type
      if before[[ table, col ]].limit.nil?
        assert_nil after_up.limit
      else
        assert_equal before[[ table, col ]].limit, after_up.limit
      end
    end

    run_migration(:down, schema_migration)
    connection.schema_cache.clear!
    targets.each do |table, col|
      after_down = column_for(connection, table, col)
      assert_equal before[[ table, col ]].type, after_down.type
      if before[[ table, col ]].limit.nil?
        assert_nil after_down.limit
      else
        assert_equal before[[ table, col ]].limit, after_down.limit
      end
    end
    run_migration(:up, schema_migration)
    connection.schema_cache.clear!
  end

  def load_upgrade_migration_class
    unless defined?(UseUtf8mb4BinCollationForActiveSearchArTerms)
      TOPLEVEL_BINDING.eval(File.read(TEMPLATE_PATH), TEMPLATE_PATH)
    end
    UseUtf8mb4BinCollationForActiveSearchArTerms
  end

  def load_schema_upgrade_migration_class
    unless defined?(UpgradeActiveSearchActiveRecordSchema)
      TOPLEVEL_BINDING.eval(File.read(SCHEMA_TEMPLATE_PATH), SCHEMA_TEMPLATE_PATH)
    end
    UpgradeActiveSearchActiveRecordSchema
  end

  def load_mysql_float_doc_id_migration_class
    unless defined?(UpgradeActiveSearchActiveRecordMysqlFloatAndDocumentId)
      TOPLEVEL_BINDING.eval(File.read(MYSQL_FLOAT_DOC_ID_TEMPLATE_PATH), MYSQL_FLOAT_DOC_ID_TEMPLATE_PATH)
    end
    UpgradeActiveSearchActiveRecordMysqlFloatAndDocumentId
  end

  def verify_mysql_float_and_doc_id_upgrade(connection, migration_class)
    float_index = define_index(:upgrade_mysql_float_docs) do
      text :title
      float :price
    end
    doc_col = connection.columns(:active_search_ar_documents).find { |col| col.name == "document_id" }
    float_col = connection.columns(:active_search_ar_field_values).find { |col| col.name == "float_value" }

    legacy_collation = legacy_mysql_collation(connection)
    connection.change_column :active_search_ar_documents, :document_id, :string,
      null: false, limit: doc_col.limit, collation: legacy_collation
    connection.change_column :active_search_ar_field_values, :float_value, :float,
      limit: 24, null: float_col.null
    connection.schema_cache.clear!

    # Confirm legacy collation triggers a clear AdapterError wrapping StatementInvalid instead of KeyError.
    # Use a value with >6 significant digits because MySQL 8 text protocol formats FLOAT(24) to FLT_DIG
    # (6 digits), which masks precision loss for shorter decimals like 19.99 during Ruby-side comparisons.
    high_precision_float = 123_456.78
    @adapter.add(float_index, document(id: "abc", data: { title: "lower", price: high_precision_float }, definition: float_index.definition))
    collision_error = assert_raises(ActiveSearch::AdapterError) do
      @adapter.add(float_index, document(id: "ABC", data: { title: "upper", price: 0.1 }, definition: float_index.definition))
    end
    assert_instance_of ActiveRecord::StatementInvalid, collision_error.cause
    assert_match(/utf8mb4_bin/, collision_error.cause.message)

    # Confirm 32-bit float loses precision on 123_456.78 before upgrade.
    eq_before = @adapter.search(float_index, ActiveSearch::QueryContext.new(
      conditions: ActiveSearch::Conditions.new([
        ActiveSearch::Conditions::Condition.new(field: :price, value: high_precision_float)
      ])
    ))
    assert_equal 0, eq_before[:total]

    run_migration(:up, migration_class)
    connection.schema_cache.clear!
    upgraded_doc_col = connection.columns(:active_search_ar_documents).find { |col| col.name == "document_id" }
    upgraded_float_col = connection.columns(:active_search_ar_field_values).find { |col| col.name == "float_value" }
    assert_equal "utf8mb4_bin", upgraded_doc_col.collation
    assert_equal 53, upgraded_float_col.limit

    # Idempotent second run.
    run_migration(:up, migration_class)
    connection.schema_cache.clear!
    assert_equal "utf8mb4_bin", connection.columns(:active_search_ar_documents).find { |col| col.name == "document_id" }.collation
    assert_equal 53, connection.columns(:active_search_ar_field_values).find { |col| col.name == "float_value" }.limit

    # Case-distinct document IDs and 64-bit floats now work accurately.
    @adapter.add(float_index, document(id: "ABC", data: { title: "upper", price: high_precision_float }, definition: float_index.definition))
    eq_after = @adapter.search(float_index, ActiveSearch::QueryContext.new(
      conditions: ActiveSearch::Conditions.new([
        ActiveSearch::Conditions::Condition.new(field: :price, value: high_precision_float)
      ])
    ))
    assert_equal [ "ABC" ], eq_after[:results].map { |row| row[:id] }

    assert_raises(ActiveRecord::IrreversibleMigration) { run_migration(:down, migration_class) }
  ensure
    doc_col = connection.columns(:active_search_ar_documents).find { |col| col.name == "document_id" }
    float_col = connection.columns(:active_search_ar_field_values).find { |col| col.name == "float_value" }
    connection.change_column :active_search_ar_documents, :document_id, :string,
      null: false, limit: doc_col&.limit, collation: "utf8mb4_bin"
    connection.change_column :active_search_ar_field_values, :float_value, :float,
      limit: 53, null: float_col&.null
    connection.schema_cache.clear!
  end

  def run_migration(direction, migration_class = @migration_class)
    previous_verbose = ActiveRecord::Migration.verbose
    ActiveRecord::Migration.verbose = false
    migration_class.new.migrate(direction)
  ensure
    ActiveRecord::Migration.verbose = previous_verbose
  end

  def term_column(connection)
    connection.columns(:active_search_ar_terms).find { |col| col.name == "term" }
  end

  def legacy_mysql_collation(connection)
    %w[utf8mb4_0900_ai_ci utf8mb4_general_ci].find do |collation|
      connection.select_value("SHOW COLLATION LIKE #{connection.quote(collation)}")
    end || raise("No suitable case-insensitive utf8mb4 collation found on server")
  end

  def verify_mysql_upgrade(connection)
    legacy_collation = legacy_mysql_collation(connection)
    connection.change_column :active_search_ar_terms, :term, :string,
      null: false, limit: term_column(connection).limit, collation: legacy_collation
    connection.schema_cache.clear!
    assert_equal legacy_collation, term_column(connection).collation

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
