require "test_helper"
require "tmpdir"

class ConcurrencyTest < ActiveSearchActiveRecordTest
  ROUNDS = 20

  def setup
    @sqlite_tmpdir = nil
    @switched_connection = false
    if sqlite_adapter?
      @original_db_config = ActiveRecord::Base.connection_db_config.configuration_hash
      @sqlite_tmpdir = Dir.mktmpdir("asar-concurrency-sqlite")
      @sqlite_path = File.join(@sqlite_tmpdir, "concurrency.sqlite3")
      ActiveRecord::Base.establish_connection(
        adapter: "sqlite3",
        database: @sqlite_path,
        pool: 4,
        timeout: Integer(ENV.fetch("ASAR_SQLITE_TIMEOUT", 5000))
      )
      ActiveRecord::Base.logger = nil
      @switched_connection = true
      define_asar_test_schema!
    end
    super
    @index = define_index(:concurrent_articles) do
      text :title
      text :content
      integer :account_id
      string :status
    end
  end

  def teardown
    if @switched_connection
      ActiveRecord::Base.connection_pool.disconnect!
      ActiveRecord::Base.establish_connection(@original_db_config)
      ActiveRecord::Base.logger = nil
      define_asar_test_schema!
      FileUtils.remove_entry(@sqlite_tmpdir) if @sqlite_tmpdir && File.exist?(@sqlite_tmpdir)
    end
    super
  end

  test "two connections concurrently replacing an existing document leave one coherent version" do
    seed_adapter = ActiveSearchActiveRecord::Adapter.new
    seed_adapter.add(@index, version_document("seed", 0))

    run_concurrent_replacements
  end

  test "two connections concurrently inserting and replacing a new document leave one coherent version" do
    run_concurrent_replacements
  end

  test "concurrent writer inside a transaction with a prior snapshot resolves shared terms" do
    skip "SQLite holds a database-level lock across an open transaction" if sqlite_adapter?

    index_name = @index.index_name.to_s
    snap_taken = Queue.new
    writer_a_done = Queue.new
    errors = Queue.new

    thread_b = Thread.new do
      adapter = ActiveSearchActiveRecord::Adapter.new
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        ActiveRecord::Base.transaction do
          # Establishes a REPEATABLE READ snapshot on MySQL before writer A commits.
          connection.select_value("SELECT COUNT(*) FROM active_search_ar_terms")
          snap_taken << true
          writer_a_done.pop
          adapter.add(@index, ActiveSearch::Document.new(
            id: "snap-2",
            data: { title: "Sharedsnap", content: "two", account_id: 2, status: "b" },
            definition: @index.definition
          ))
        end
      end
    rescue StandardError => e
      writer_a_done << true if writer_a_done.empty?
      errors << [ "b", e ]
    end

    thread_a = Thread.new do
      adapter = ActiveSearchActiveRecord::Adapter.new
      ActiveRecord::Base.connection_pool.with_connection do
        snap_taken.pop
        adapter.add(@index, ActiveSearch::Document.new(
          id: "snap-1",
          data: { title: "Sharedsnap", content: "one", account_id: 1, status: "a" },
          definition: @index.definition
        ))
      end
    rescue StandardError => e
      errors << [ "a", e ]
    ensure
      writer_a_done << true
    end

    [ thread_a, thread_b ].each(&:join)

    captured_errors = []
    captured_errors << errors.pop until errors.empty?
    assert_empty captured_errors,
      "Expected no exceptions with prior snapshot, got: " \
      "#{captured_errors.map { |w, e| "#{w}: #{e.class}: #{e.message}" }.join('; ')}"

    assert_equal 2, ActiveSearchActiveRecord::Models::Document.where(index_name: index_name).count
    assert_equal 2, ActiveSearchActiveRecord::Adapter.new.search(@index, ActiveSearch::QueryContext.new(query: "Sharedsnap"))[:total]
  end

  test "replace and remove inside a transaction with a prior snapshot keep document_frequency exact" do
    skip "SQLite holds a database-level lock across an open transaction" if sqlite_adapter?

    index_name = @index.index_name.to_s
    snap_taken = Queue.new
    writer_a_done = Queue.new
    errors = Queue.new

    # Replace case: writer B opens a REPEATABLE READ snapshot before writer A inserts doc "snap-r".
    # Without a locking read on postings, writer B misses writer A's postings and double-increments df.
    thread_b = Thread.new do
      adapter = ActiveSearchActiveRecord::Adapter.new
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        ActiveRecord::Base.transaction do
          connection.select_value("SELECT COUNT(*) FROM active_search_ar_postings")
          snap_taken << true
          writer_a_done.pop
          adapter.add(@index, ActiveSearch::Document.new(
            id: "snap-r",
            data: { title: "Sharedreplace versiontwo", content: "two", account_id: 2, status: "b" },
            definition: @index.definition
          ))
        end
      end
    rescue StandardError => e
      writer_a_done << true if writer_a_done.empty?
      errors << [ "b", e ]
    end

    thread_a = Thread.new do
      adapter = ActiveSearchActiveRecord::Adapter.new
      ActiveRecord::Base.connection_pool.with_connection do
        snap_taken.pop
        adapter.add(@index, ActiveSearch::Document.new(
          id: "snap-r",
          data: { title: "Sharedreplace versionone", content: "one", account_id: 1, status: "a" },
          definition: @index.definition
        ))
      end
    rescue StandardError => e
      errors << [ "a", e ]
    ensure
      writer_a_done << true
    end

    [ thread_a, thread_b ].each(&:join)
    captured_errors = []
    captured_errors << errors.pop until errors.empty?
    assert_empty captured_errors, "Unexpected errors during replace: #{captured_errors.inspect}"

    assert_equal 1, ActiveSearchActiveRecord::Models::Document.where(index_name: index_name, document_id: "snap-r").count
    assert_equal 1, ActiveSearchActiveRecord::Models::Term.find_by!(index_name: index_name, term: "sharedreplace").document_frequency
    assert_equal 0, ActiveSearchActiveRecord::Models::Term.find_by!(index_name: index_name, term: "versionone").document_frequency
    assert_equal 1, ActiveSearchActiveRecord::Models::Term.find_by!(index_name: index_name, term: "versiontwo").document_frequency
    assert_equal 1, ActiveSearchActiveRecord::Models::IndexStat.find_by!(index_name: index_name, field: ActiveSearchActiveRecord::Adapter::DOCUMENT_COUNT_FIELD).document_count

    # Remove case: writer B opens a REPEATABLE READ snapshot before writer A inserts doc "snap-d".
    # Without a locking read on postings, writer B deletes writer A's postings without decrementing df.
    snap_taken = Queue.new
    writer_a_done = Queue.new
    thread_b = Thread.new do
      adapter = ActiveSearchActiveRecord::Adapter.new
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        ActiveRecord::Base.transaction do
          connection.select_value("SELECT COUNT(*) FROM active_search_ar_postings")
          snap_taken << true
          writer_a_done.pop
          adapter.remove(@index, "snap-d")
        end
      end
    rescue StandardError => e
      writer_a_done << true if writer_a_done.empty?
      errors << [ "b-remove", e ]
    end

    thread_a = Thread.new do
      adapter = ActiveSearchActiveRecord::Adapter.new
      ActiveRecord::Base.connection_pool.with_connection do
        snap_taken.pop
        adapter.add(@index, ActiveSearch::Document.new(
          id: "snap-d",
          data: { title: "Sharedremove", content: "temp", account_id: 3, status: "c" },
          definition: @index.definition
        ))
      end
    rescue StandardError => e
      errors << [ "a-insert", e ]
    ensure
      writer_a_done << true
    end

    [ thread_a, thread_b ].each(&:join)
    captured_errors = []
    captured_errors << errors.pop until errors.empty?
    assert_empty captured_errors, "Unexpected errors during remove: #{captured_errors.inspect}"

    assert_equal 0, ActiveSearchActiveRecord::Models::Document.where(index_name: index_name, document_id: "snap-d").count
    assert_equal 0, ActiveSearchActiveRecord::Models::Term.find_by!(index_name: index_name, term: "sharedremove").document_frequency
  end

  test "SQLite writer retries through a 300ms write lock with a short connection timeout" do
    skip "SQLite-specific busy lock contention test" unless sqlite_adapter?

    with_sqlite_timeout(20) do
      locked = Queue.new
      holder_error = Queue.new
      holder_thread = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do |connection|
          connection.execute("BEGIN IMMEDIATE")
          locked << connection.raw_connection.object_id
          sleep 0.3
          connection.execute("ROLLBACK")
        end
      rescue StandardError => e
        locked << nil if locked.empty?
        holder_error << e
      end

      holder_raw_id = locked.pop
      assert holder_error.empty?, -> { "Holder failed: #{holder_error.pop.inspect}" }

      writer_raw_id = nil
      elapsed = nil
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        writer_raw_id = connection.raw_connection.object_id
        started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        ActiveSearchActiveRecord::Adapter.new.add(@index, version_document("a", 1))
        elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at
      end

      holder_thread.join
      assert holder_error.empty?, -> { "Holder failed: #{holder_error.pop.inspect}" }
      refute_equal holder_raw_id, writer_raw_id, "Expected distinct SQLite connections for holder and writer"
      assert_operator elapsed, :>=, 0.25, "Expected writer to wait through the 300ms lock"

      results = ActiveSearchActiveRecord::Adapter.new.search(@index, ActiveSearch::QueryContext.new(query: "versionaround1"))
      assert_equal 1, results[:total]
      assert_equal [ "shared-1" ], results[:results].map { |row| row[:id] }
    end
  end

  test "SQLite writer raises StatementTimeout wrapping BusyException when lock exceeds budget" do
    skip "SQLite-specific busy lock contention test" unless sqlite_adapter?

    with_sqlite_timeout(20) do
      locked = Queue.new
      release = Queue.new
      holder_error = Queue.new
      holder_thread = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do |connection|
          connection.execute("BEGIN IMMEDIATE")
          locked << connection.raw_connection.object_id
          release.pop(timeout: 5)
        ensure
          begin
            connection.execute("ROLLBACK")
          rescue StandardError
            nil
          end
        end
      rescue StandardError => e
        locked << nil if locked.empty?
        holder_error << e
      end

      holder_raw_id = locked.pop
      assert holder_error.empty?, -> { "Holder failed: #{holder_error.pop.inspect}" }

      writer_raw_id = nil
      elapsed = nil
      error = nil
      budget = ActiveSearchActiveRecord::Adapter::SQLITE_BUSY_RETRY_BUDGET
      begin
        ActiveRecord::Base.connection_pool.with_connection do |connection|
          writer_raw_id = connection.raw_connection.object_id
          started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          error = assert_raises(ActiveSearch::AdapterError) do
            ActiveSearchActiveRecord::Adapter.new.add(@index, version_document("b", 1))
          end
          elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at
        end
      ensure
        release << true
        holder_thread.join
      end

      assert holder_error.empty?, -> { "Holder failed: #{holder_error.pop.inspect}" }
      refute_equal holder_raw_id, writer_raw_id, "Expected distinct SQLite connections for holder and writer"
      assert_kind_of ActiveRecord::StatementTimeout, error.cause
      assert_equal "SQLite3::BusyException", error.cause.cause&.class&.name
      assert_operator elapsed, :>=, budget - 0.1, "Expected writer to retry until busy budget"
      assert_operator elapsed, :<, budget + 1.0, "Expected writer to stop promptly after busy budget"
      assert_equal 0, ActiveSearchActiveRecord::Models::Document.where(index_name: @index.index_name.to_s).count
    end
  end

  private

  def with_sqlite_timeout(timeout_ms)
    ActiveRecord::Base.connection_pool.disconnect!
    ActiveRecord::Base.establish_connection(
      adapter: "sqlite3",
      database: @sqlite_path,
      pool: 4,
      timeout: timeout_ms
    )
    ActiveRecord::Base.logger = nil
    yield
  ensure
    ActiveRecord::Base.connection_pool.disconnect!
    ActiveRecord::Base.establish_connection(
      adapter: "sqlite3",
      database: @sqlite_path,
      pool: 4,
      timeout: Integer(ENV.fetch("ASAR_SQLITE_TIMEOUT", 5000))
    )
    ActiveRecord::Base.logger = nil
  end

  def sqlite_adapter?
    ActiveRecord::Base.connection.adapter_name.match?(/sqlite/i)
  end

  def connection_identity(connection)
    case connection.adapter_name
    when /postgre/i
      [ connection.object_id, connection.select_value("SELECT pg_backend_pid()") ]
    when /mysql/i
      [ connection.object_id, connection.select_value("SELECT CONNECTION_ID()") ]
    else
      [ connection.object_id, connection.raw_connection.object_id ]
    end
  end

  def version_document(writer, round)
    writer_offset = writer == "a" ? 100 : 200
    ActiveSearch::Document.new(
      id: "shared-1",
      data: {
        title: "Shared commonword version#{writer}round#{round}",
        content: "payload#{writer}round#{round} sharedtoken",
        account_id: writer_offset + round,
        status: "status_#{writer}_#{round}"
      },
      definition: @index.definition
    )
  end

  def run_concurrent_replacements
    errors = Queue.new
    identities = Queue.new
    barrier_mutex = Mutex.new
    barrier_cv = ConditionVariable.new
    waiting = 0
    generation = 0
    aborted = false

    sync_round = lambda do
      barrier_mutex.synchronize do
        return if aborted

        my_gen = generation
        waiting += 1
        if waiting == 2
          waiting = 0
          generation += 1
          barrier_cv.broadcast
        else
          barrier_cv.wait(barrier_mutex) while generation == my_gen && !aborted
        end
      end
    end

    abort_barrier = lambda do
      barrier_mutex.synchronize do
        aborted = true
        barrier_cv.broadcast
      end
    end

    threads = %w[a b].map do |writer|
      Thread.new do
        adapter = ActiveSearchActiveRecord::Adapter.new
        ActiveRecord::Base.connection_pool.with_connection do |connection|
          identities << connection_identity(connection)
          sync_round.call

          (1..ROUNDS).each do |round|
            sync_round.call
            adapter.add(@index, version_document(writer, round))
          end
        end
      rescue StandardError => e
        abort_barrier.call
        errors << [ writer, e ]
      end
    end

    threads.each(&:join)

    captured_errors = []
    captured_errors << errors.pop until errors.empty?
    assert_empty captured_errors,
      "Expected no exceptions from concurrent writers, got: " \
      "#{captured_errors.map { |w, e| "#{w}: #{e.class}: #{e.message}" }.join('; ')}"

    captured_ids = []
    captured_ids << identities.pop until identities.empty?
    assert_equal 2, captured_ids.length
    assert_equal 2, captured_ids.map(&:first).uniq.length, "Expected two distinct ActiveRecord connections"
    assert_equal 2, captured_ids.map(&:last).uniq.length, "Expected two distinct database backend connections"

    assert_coherent_final_state
  end

  def assert_coherent_final_state
    index_name = @index.index_name.to_s
    docs = ActiveSearchActiveRecord::Models::Document.where(index_name: index_name, document_id: "shared-1").to_a
    assert_equal 1, docs.length, "Expected exactly 1 document row"
    doc = docs.first

    fields = JSON.parse(doc.fields_json)
    match = /\Astatus_(a|b)_(\d+)\z/.match(fields.fetch("status"))
    assert match, "Unexpected final status: #{fields['status'].inspect}"
    winner_writer = match[1]
    winner_round = match[2].to_i
    expected_account_id = (winner_writer == "a" ? 100 : 200) + winner_round

    assert_equal expected_account_id, fields.fetch("account_id")

    reader = ActiveSearchActiveRecord::Adapter.new
    search = ->(q) { reader.search(@index, ActiveSearch::QueryContext.new(query: q)) }

    winner_title_term = "version#{winner_writer}round#{winner_round}"
    winner_content_term = "payload#{winner_writer}round#{winner_round}"

    title_res = search.call(winner_title_term)
    assert_equal 1, title_res[:total], "Expected winning title term #{winner_title_term} to match 1 doc"
    assert_equal [ "shared-1" ], title_res[:results].map { |row| row[:id] }

    content_res = search.call(winner_content_term)
    assert_equal 1, content_res[:total], "Expected winning content term #{winner_content_term} to match 1 doc"

    common_res = search.call("commonword")
    assert_equal 1, common_res[:total]
    assert_equal 1, ActiveSearchActiveRecord::Models::Term.find_by!(index_name: index_name, term: "commonword").document_frequency

    %w[a b].each do |writer|
      (1..ROUNDS).each do |round|
        next if writer == winner_writer && round == winner_round

        loser_term = "version#{writer}round#{round}"
        assert_equal 0, search.call(loser_term)[:total], "Stale term #{loser_term} still matched"
        term_row = ActiveSearchActiveRecord::Models::Term.find_by(index_name: index_name, term: loser_term)
        assert_equal 0, term_row.document_frequency, "Stale term #{loser_term} has nonzero document_frequency" if term_row
      end
    end

    assert_equal 0, ActiveSearchActiveRecord::Models::Posting.where.not(document_row_id: doc.id).count,
      "Found orphan postings"
    assert_operator ActiveSearchActiveRecord::Models::Posting.where(document_row_id: doc.id).count, :>, 0,
      "Expected postings for surviving document"

    assert_equal 0, ActiveSearchActiveRecord::Models::FieldValue.where.not(document_row_id: doc.id).count,
      "Found orphan field values"
    assert_equal [ expected_account_id ],
      ActiveSearchActiveRecord::Models::FieldValue.where(document_row_id: doc.id, field: "account_id").pluck(:integer_value)
    assert_equal [ "status_#{winner_writer}_#{winner_round}" ],
      ActiveSearchActiveRecord::Models::FieldValue.where(document_row_id: doc.id, field: "status").pluck(:string_value)

    actual_dfs = ActiveSearchActiveRecord::Models::Posting.joins(:term)
      .where(active_search_ar_terms: { index_name: index_name })
      .distinct.pluck(:term_id, :document_row_id)
      .group_by(&:first).transform_values(&:length)

    ActiveSearchActiveRecord::Models::Term.where(index_name: index_name).find_each do |term|
      assert_equal actual_dfs.fetch(term.id, 0), term.document_frequency,
        "document_frequency mismatch for term #{term.term.inspect}"
    end

    expected_doc_count = ActiveSearchActiveRecord::Models::Document.where(index_name: index_name).count
    expected_field_stats = Hash.new { |hash, key| hash[key] = [ 0, 0 ] }
    ActiveSearchActiveRecord::Models::Document.where(index_name: index_name).pluck(:field_lengths_json).each do |json|
      JSON.parse(json).each do |field, length|
        entry = expected_field_stats[field]
        entry[0] += 1
        entry[1] += length.to_i
      end
    end

    actual_stats = ActiveSearchActiveRecord::Models::IndexStat.where(index_name: index_name)
      .pluck(:field, :document_count, :length_sum)
      .to_h { |field, count, sum| [ field, [ count, sum ] ] }

    assert_equal [ expected_doc_count, 0 ], actual_stats[ActiveSearchActiveRecord::Adapter::DOCUMENT_COUNT_FIELD],
      "index document_count stat mismatch"
    expected_field_stats.each do |field, (count, sum)|
      assert_equal [ count, sum ], actual_stats[field],
        "index field stat mismatch for #{field.inspect}"
    end
  end
end
