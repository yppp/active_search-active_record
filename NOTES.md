# Prototype notes

## 2026-12-18 — start

- Target: `active_search-active-record`, an alpha Active Search custom adapter backed only by ordinary Active Record tables.
- Upstream contract is pinned to `rails-active_search` commit `1fb3967` in `../rails-active_search-ref`.
- Planned schema uses the required `active_search_ar_` documents, terms, postings, and field-values tables.
- Planned tokenizer: Unicode NFKC + case folding; Latin word runs; CJK unigrams and bigrams. Latin internal `.`, `_`, and `-` will be retained only between alphanumeric characters; otherwise runs are split.
- Planned transaction behavior: direct adapter writes join the caller's Active Record transaction. Active Search's `has_search` callbacks remain after-commit callbacks and are not claimed to share the model save transaction.
- No upstream posting, GitHub repository, or gem publication will be made.

## 2026-12-18 — baseline and profile

- Baseline verification before optimization: `bundle exec rake test` — 46 runs, 108 assertions, 0 failures, 0 errors, 0 skips.
- Baseline 1,000-document profile used the original 18 English / 13 Japanese vocabulary, seed 20260718, three runs per query plus warmups.
- Baseline indexing: 29.087 s, 34.4 docs/sec. The write profile was dominated by SQLite statement preparation/step and Active Record object/association overhead. The old path issued a term `find_or_create_by!` lookup/insert per term occurrence, one INSERT per posting, one INSERT per field value, and separate document-frequency work per document.
- Baseline query phase: 8.644 s for 5 query types × (1 warmup + 3 runs). The query profile's largest adapter frame was `score_documents`; Active Record attribute reads (`term_id`, `document_row_id`, primary key) and repeated array scans over loaded posting objects dominated scoring. The old path loaded full AR posting objects, loaded field values one document at a time for filters/sorts, and parsed field-length JSON for every candidate.
- Baseline result for the original 10,000-document run was supplied in the optimization brief: approximately 33 docs/sec and query phase unfinished after 16 minutes. The precise baseline at 1,000 documents above is the comparison used for optimization work.

## 2026-12-18 — write and query optimization

- Write path now tokenizes the batch once, uses an in-batch term set/cache, bulk-upserts document rows, bulk-inserts terms/postings/field values in 500-row chunks, and aggregates document-frequency deltas. Updates still replace postings and field values and remain inside the caller's Active Record transaction.
- Frequency values are recomputed from distinct `(term_id, document_row_id)` postings after each replacement/removal. This is slower than a pure delta update but avoids stale counts when the same term appears in multiple fields and keeps replacement semantics exact. The per-batch recompute remains a known cost.
- Query path now uses `pluck`/raw rows rather than AR instances for candidates, postings, documents, field values, and sort values. Text-only queries do not load field values. Postings are grouped by term/document before scoring instead of repeatedly scanning the complete posting array. Average field lengths are cached per adapter/index and invalidated after writes.
- Post-processing and highlighting remain Ruby-side. Phrase verification parses positions JSON for candidate documents.
- Full test suite after optimization, including new bulk-write regression tests: `bundle exec rake test` — 49 runs, 119 assertions, 0 failures, 0 errors, 0 skips.
- Optimized 1,000-document legacy-corpus profile: indexing 2.818 s, 354.8 docs/sec; query phase 3.711 s. This is a 10.3× indexing improvement at 1,000 documents.
- Benchmark corpus was expanded to 2,000 English and 1,000 Japanese terms with a Zipf-like distribution and similar document lengths. Default `QUERY_RUNS` is 20. Progress is flushed during generation, indexing, and every query. The legacy `検索` high-frequency case is retained as an explicitly labelled worst case.

## 2026-12-18 — final benchmark

- Command: `DOCUMENT_COUNT=10000 QUERY_RUNS=20 bundle exec ruby bench/benchmark.rb`.
- Ruby 4.0.10, Rails 8.1.4.1, SQLite 3.54.1, seed 20260718.
- Indexing: 36.512 s, 273.9 docs/sec. The 500 docs/sec target was missed.
- Rows: 10,000 documents; 3,010 terms; 416,115 postings; 40,000 field values.
- SQLite file: 39,170,048 bytes.
- Query p50/p95: Japanese term 611.143/657.419 ms; English term 23.777/29.346 ms; phrase 976.877/1,035.088 ms; text + filter 22.696/23.622 ms; filter only 224.550/275.211 ms; labelled legacy worst case 133.156/141.099 ms.
- Target status: the term-query p50 target of 100 ms was missed for the selected Japanese term (611.143 ms) but met for the English term (23.777 ms). The selected Japanese compound term is emitted as multiple bigrams and matched 9,959/10,000 documents, so it is also a high-frequency candidate set.
- Both the old high-frequency `検索` case and the realistic-corpus results are reported; the benchmark was not changed to hide the slow path.

## Known gaps

- BM25 scoring and phrase/highlight processing remain in Ruby and scale with the candidate set. A very common term can still make a query expensive.
- Filter-only queries scan document and field-value rows rather than compiling all filter predicates into one SQL query.
- The benchmark corpus is synthetic. Its vocabulary and distribution are more realistic than the original benchmark, but it does not model a production corpus or natural-language frequency tables.
- Performance benchmarks have only been measured on SQLite, not on PostgreSQL or MySQL.
- MySQL `REPEATABLE-READ` caveat: `recompute_all_frequencies` uses a plain `SELECT DISTINCT`, so a writer inside an outer transaction with an earlier snapshot may temporarily write a stale `document_frequency` until the next write.
- PostgreSQL deadlock-in-outer-transaction caveat: a real `PG::TRDeadlockDetected` aborts the entire transaction block rather than just a savepoint; `with_write_retry` recovers cleanly at top-level transactions (the normal `after_commit` / direct `adapter.add` path).

## 2026-12-19 — Codex review fixes

1. **Intra-clause AND semantics for unquoted multi-term chunks**: `documents_for_clause` previously returned documents matching *any* term in a clause, so multi-bigram CJK runs (e.g., `全文検索`) and punctuation-split chunks (e.g., `ruby/rails`) used OR semantics within the chunk. Updated `documents_for_clause` to require `required_terms.length` matching terms (`term_ids.length == required_terms.length` and `GROUP BY document_row_id HAVING COUNT(DISTINCT term_id) = ?` when `required_terms.length > 1`; also pre-filters phrase candidates before checking consecutive positions). `operator: :or` applies between separate clauses while keeping each multi-term chunk AND-scoped, matching the README's CJK rule. Note: `ruby-rails` with a single internal hyphen remains a single token under the documented `Tokenizer::LATIN_RUN` rule (`ruby-on_rails.rb` test); punctuation such as `/` splits into multiple tokens and is tested directly. Added tests for multi-bigram CJK (excluding one-bigram and missing-middle-bigram docs), punctuation chunk `ruby/rails`, and `operator: :or` interaction; updated `README.md`.
2. **Stale BM25 field-average cache on individual write/delete**: Added `invalidate_field_length_cache(index_name)` after every successful individual `write` and `delete`, matching `flush` and `perform_drop`. Added a regression test that populates the cache via `search`, writes and deletes via individual `add`/`remove`, and checks both `average_lengths` and BM25 scores against a fresh adapter instance.
3. **Concurrent writes for the same document**: Added deterministic-order row locking (`.order(:id).lock`) when selecting existing document rows in `remove_documents` (a no-op on SQLite, `FOR UPDATE` on PostgreSQL and MySQL) and wrapped `write`, `delete`, and `flush` in `with_write_retry`, which runs each attempt inside a savepoint (`transaction(requires_new: true)`) and retries up to `MAX_WRITE_RETRIES` (3) times on `ActiveRecord::RecordNotUnique` and `ActiveRecord::Deadlocked`. A true multi-connection `RecordNotUnique` race is impractical to reproduce on SQLite because SQLite serializes writers at the database level rather than row-locking, so the retry and savepoint rollback paths are tested directly (including retry exhaustion and preservation of existing rows).
4. **Unused `hit_fields` in query plan**: Checked the pinned `rails-active_search` contract (`Base#search` / `Base#project_hit_fields` / `Database#execute_query` / `Hit`). `Base#search` already slices after `execute_query`, but `Adapter#result_for` ignored `plan.hit_fields` and always deserialized and cast the full stored JSON hash (so direct `execute_query` calls and `native` modifiers saw unrequested fields). Updated `result_for` via `selected_hit_fields(plan)` to slice to `(plan.hit_fields || plan.definition.field_names).map(&:to_sym)` before type casting (returning `{}` when `hit_fields` is `[]`, and all declared fields when `hit_fields` is `nil`). Added tests covering direct `execute_query`, `search`, and empty `hit_fields: []`.
5. **Missing-table error on write/delete/flush**: Extracted `ensure_tables_exist!` from `observe_index` and called it at the start of `write`, `delete`, and `flush` so missing tables always raise `ActiveRecord::StatementInvalid` naming the missing tables and `rails generate active_search_active_record:install` even when `observe_index` is already cached or only `delete`/`flush` runs. Expanded the write-path missing-table test to warm `observed_schema` first and cover `add`, `remove`, remove-only `flush_batch`, and cached-add `flush_batch`.
6. **Minor — prefix scoring and HTML escaping highlight test**: `prefix_term_rows` previously queried only `prefixes.first`. Updated it to OR `term LIKE ?` across all unique prefix clauses and deduplicated `term_rows` by term id (`uniq!(&:first)`) so overlapping prefixes or literal/prefix overlap are not double-scored. Added a two-prefix scoring test (`prog* guid*` and overlapping `pro* prog*`). A basic HTML-escaping highlight test already existed; strengthened it to assert `&lt;script&gt;x&lt;/script&gt;`, forged `&lt;mark&gt;fake&lt;/mark&gt;`, and `html_safe?`.

### Local verification status

- `bundle install` could not run the test suite in this environment (Ruby 3.2.3; lockfile generated with Bundler 4.0.20 / Ruby 4.0.10 / Rails 8.1.4.1): Bundler reported `The path '/home/hatch/workspace/active-search-active-record/rails-active_search-ref' does not exist.` because the reference checkout sits at `../../rails-active_search-ref` here rather than `../rails-active_search-ref`. `Gemfile` and `Gemfile.lock` were left unchanged to preserve compatibility with the canonical verification environment.
- Syntax checks (`ruby -c`) passed for all changed Ruby files: `lib/active_search_active_record/adapter.rb`, `test/adapter_test.rb`, and `test/coverage_test.rb`.
- Full test suite (`bundle exec rake test`) was **not** executed here and must be run on the canonical environment.

## 2026-12-19 — multi-database portability and concurrency verification

### Environment

- Canonical box: Ruby 4.0.10 (`aarch64-linux`), Bundler 4.0.20, Rails/ActiveRecord 8.1.4.1, `pg 1.7.1`, `mysql2 0.5.7`, `sqlite3 2.10.2`.
- Throwaway Docker containers (stopped and removed after verification):
  - `asar-pg`: `postgres:16-alpine` (PostgreSQL 16.16) on `127.0.0.1:55440`.
  - `asar-mysql`: `mysql:8.0` (MySQL 8.0.46) on `127.0.0.1:33340`.
- Build prerequisites installed via apt on the box to compile `mysql2-0.5.7`: `default-libmysqlclient-dev 1.1.0build1` (pulled `libmysqlclient-dev 8.0.46-0ubuntu0.24.04.6`, `libmysqlclient21`, `libzstd-dev`, `mysql-common`). `libpq-dev` and `pg 1.7.1` were already installed.

### Commands

```sh
# SQLite (default, :memory: for main suite; temp file DB for concurrency_test.rb)
bundle exec rake test

# PostgreSQL 16.16
ASAR_TEST_DB=postgresql DATABASE_URL="postgresql://asar:asar_test_pw@127.0.0.1:55440/asar_test" bundle exec rake test

# MySQL 8.0.46
ASAR_TEST_DB=mysql2 DATABASE_URL="mysql2://asar:asar_test_pw@127.0.0.1:33340/asar_test" bundle exec rake test
```

### Suite results

| Stage | SQLite | PostgreSQL 16.16 | MySQL 8.0.46 |
| --- | --- | --- | --- |
| Baseline (before adapter fixes) | 56 runs, 166 assertions, 0F/0E/0S | 56 runs, 44 assertions, 1F/44E/0S (`multiple assignments to same column "updated_at"`) | 56 runs, 166 assertions, 0F/0E/0S |
| After `upsert_all` fix (+ `concurrency_test.rb`) | 58 runs, 528 assertions, 0F/0E/0S | 58 runs, 46 assertions, 2F/45E/0S (`argument of CASE/WHEN must be type boolean`) | 58 runs, 528 assertions, 0F/0E/0S |
| After `CASE id` fix | 58 runs, 528 assertions, 0F/0E/0S | 58 runs, 528 assertions, 0F/0E/0S | 58 runs, 528 assertions, 0F/0E/0S |
| Final (after all fixes + regression tests) | 61 runs, 536 assertions, 0F/0E/1S* | 61 runs, 540 assertions, 0F/0E/0S | 61 runs, 540 assertions, 0F/0E/0S |

\* The 1 skip on SQLite is the MVCC `REPEATABLE-READ` prior-snapshot test (`concurrent writer inside a transaction with a prior snapshot resolves shared terms`), which cannot run on SQLite because an open transaction holds a database-level lock across threads.

The real install generator migration (`CreateActiveSearchActiveRecordTables`) was also tested UP and DOWN cleanly on both PostgreSQL 16.16 (`terms.term` collation `nil`) and MySQL 8.0.46 (`terms.term` collation `"utf8mb4_bin"`).

### Concurrency test design and outcomes

`test/concurrency_test.rb` runs two threads holding distinct Active Record connections and distinct database backend connections (`pg_backend_pid()` on PostgreSQL, `CONNECTION_ID()` on MySQL, distinct `raw_connection` objects on a temp SQLite file), synchronized per round with a barrier for 20 rounds each writing distinct content to `"shared-1"`. It tests both seeded (existing row) and unseeded (initial insert race) cases, asserts zero escaping exceptions, and verifies a single coherent final version (unique winning terms searchable, all 39 losing terms absent with `document_frequency == 0`, zero orphan postings or field values, and exact `document_frequency` across all term rows).

Multi-thread stress test results (instrumented with retry counter):

- **Before in-place replacement (delete + reinsert doc row)**:
  - PostgreSQL 2t×40r (seeded): 9.65 s, `retries=40`, `docs=1 orph=0 df_bad=0`, `escaped=0` (`PG::UniqueViolation` on every contended round).
  - PostgreSQL 2t×40r (unseeded): 9.48 s, `retries=40`, `docs=1 orph=0 df_bad=0`, `escaped=0`.
  - PostgreSQL 4t×25r (unseeded): 14.64 s, `retries=146`, `docs=1 orph=0 df_bad=0`, `escaped=0`.
  - PostgreSQL 4t×25r (with deletes): 13.28 s, `retries=127`, `docs=1 orph=0 df_bad=0`, `escaped=0`.
  - PostgreSQL 6t×10r (unseeded): **5/6 threads escaped** with `ActiveRecord::RecordNotUnique` (`PG::UniqueViolation`), exhausting `MAX_WRITE_RETRIES = 3`.
  - MySQL 2t×40r (seeded): 10.86 s, `retries=0`, `escaped=0`.
  - MySQL 2t×40r (unseeded): 10.65 s, `retries=1` (`ActiveRecord::Deadlocked`), `escaped=0`.
  - MySQL 4t×25r (unseeded): 15.33 s, `retries=2` (`ActiveRecord::Deadlocked`), `escaped=0`.
  - MySQL 4t×25r (with deletes): 14.21 s, `retries=0`, `escaped=0`.
  - SQLite (`timeout: 5000`, `timeout: 10`, `timeout: 0`): all `retries=0`, `escaped=0`, `docs=1 orph=0 df_bad=0` in the barrier loop.
- **Controlled SQLite write-lock contention probe** (connection 1 holds `BEGIN IMMEDIATE` write transaction while connection 2 calls `adapter.add`):
  - `timeout=0ms`: failed in 6 ms with `ActiveRecord::StatementTimeout` (`cause=SQLite3::BusyException: database is locked`) — **not** matched by `CONCURRENCY_ERRORS` (`[RecordNotUnique, Deadlocked]`).
  - `timeout=50ms`: failed in 52 ms with `ActiveRecord::StatementTimeout` (`cause=SQLite3::BusyException`).
  - `timeout=5000ms` (Rails default): waited 261 ms (holder released at 200 ms) and succeeded.
- **After in-place replacement + `term_ids_for` locking re-read**:
  - PostgreSQL 2t×40r (seeded): 5.22 s, `retries=0`, `docs=1 orph=0 df_bad=0`, `escaped=0`.
  - PostgreSQL 4t×25r (unseeded): 7.24 s, `retries=0`, `docs=1 orph=0 df_bad=0`, `escaped=0`.
  - PostgreSQL 6t×10r (unseeded): 3.38 s, `retries=0`, `docs=1 orph=0 df_bad=0`, `escaped=0`.
  - MySQL 2t×40r (seeded): 6.17 s, `retries=0`, `docs=1 orph=0 df_bad=0`, `escaped=0`.
  - MySQL 2t×40r (unseeded): 6.08 s, `retries=0`, `docs=1 orph=0 df_bad=0`, `escaped=0`.
  - MySQL 4t×25r (unseeded): 8.53 s, `retries=0`, `docs=1 orph=0 df_bad=0`, `escaped=0`.
  - MySQL 4t×25r (with deletes): 8.40 s, `retries=0`, `docs=1 orph=0 df_bad=0`, `escaped=0`.
  - MySQL 6t×10r (unseeded): 4.23 s, `retries=0`, `docs=1 orph=0 df_bad=0`, `escaped=0`.

### Defects found and fixed

1. **PostgreSQL `upsert_all` duplicate `updated_at` assignment** (`PG::SyntaxError`): Rails 8.1 automatically manages `updated_at` in `upsert_all` when `record_timestamps` is true; passing `:updated_at` in `update_only:` emitted a duplicate assignment rejected by PostgreSQL (silently accepted by SQLite and MySQL). Removed `:updated_at` from `update_only:`.
2. **PostgreSQL `CASE WHEN <term_id>` type mismatch** (`PG::DatatypeMismatch`): `recompute_frequencies` and `apply_term_id_deltas` omitted the column operand in `CASE`, writing `CASE WHEN 1 THEN ...` instead of `CASE id WHEN 1 THEN ...`. PostgreSQL rejected it; SQLite and MySQL silently treated non-zero integers as truthy (matching the first branch). Fixed both to `CASE id WHEN #{term_id.to_i} THEN ...`.
3. **PostgreSQL delete-then-reinsert race exhausting retries**: `write` and `flush` deleted the document row and inserted a new row with a new `id`. Under PostgreSQL READ COMMITTED, waiters on `SELECT ... FOR UPDATE` received 0 rows after the delete committed, skipped deleting postings, upserted onto the replacement `id`, and hit `PG::UniqueViolation` on every contended round (exhausting `MAX_WRITE_RETRIES = 3` at 6 threads). Changed `write`/`flush`/`replace_documents` to upsert in deterministic `[index_name, document_id]` order, lock the row(s) with `.order(:id).lock`, and replace postings and field values in place.
4. **SQLite `SQLite3::BusyException` not rescued by `with_write_retry`**: Active Record 8.1 wraps `SQLite3::BusyException` as `ActiveRecord::StatementTimeout`. Added a narrow `sqlite_busy_error?` check (matching `ActiveRecord::StatementTimeout` with `cause.class.name == "SQLite3::BusyException"`) with a short bounded backoff (`0.01 * attempts` seconds, still bounded by `MAX_WRITE_RETRIES = 3`), without retrying generic `StatementTimeout` errors. SQLite's `timeout:` (default 5000 ms in Rails) remains recommended.
5. **MySQL 8.0 default `utf8mb4_0900_ai_ci` collation crashing Japanese/accented indexing**: Under `utf8mb4_0900_ai_ci`, `か`/`が`, `は`/`ば`/`ぱ`, `あ`/`ア`, and `café`/`cafe` collide in the unique index on `active_search_ar_terms.term`, causing `term_ids.fetch(...)` to raise `KeyError` (`key not found: "が"`, `key not found: "cafe"`). Set `collation: "utf8mb4_bin"` on `active_search_ar_terms.term` when running on MySQL in the migration template, dummy migration, and test schema; added a regression test.
6. **MySQL `REPEATABLE-READ` snapshot hiding concurrently committed shared terms**: Under MySQL's default `REPEATABLE-READ`, if a transaction already held an MVCC snapshot (from an earlier query or schema introspection), `INSERT ... ON DUPLICATE KEY UPDATE` followed by a plain `SELECT` in `term_ids_for` could not see a concurrently committed shared term, raising `KeyError: key not found: "shared"`. Added a locking re-read fallback (`.order(:id).lock`) only for terms missing from the initial `SELECT`, and added a regression test.

### Still unverified / open caveats

- `recompute_all_frequencies` runs a plain `SELECT DISTINCT` (PostgreSQL forbids `FOR UPDATE` with `DISTINCT`), so on MySQL `REPEATABLE-READ`, a writer inside an outer transaction that already took a snapshot can briefly write a stale `document_frequency` until the next write.
- A real PostgreSQL `PG::TRDeadlockDetected` inside an *outer* caller transaction aborts the whole transaction rather than only the savepoint; `with_write_retry` recovers cleanly at top-level transactions.
- MariaDB, older PostgreSQL/MySQL versions, multi-process deployments, and PostgreSQL/MySQL performance benchmarks have not been tested.
- Local copy `Gemfile` / `Gemfile.lock` were not re-bundled here because of the local Ruby 3.2.3 / reference-path difference noted above; Bundler resolved cleanly on the box (Ruby 4.0.10).

## 2026-12-19 — Codex final review blockers resolved

1. **Existing MySQL installs collation upgrade path**: Added `active_search_active_record:upgrade` generator (`lib/generators/active_search_active_record/upgrade/upgrade_generator.rb` and `templates/migration.rb.tt`), emitting `UseUtf8mb4BinCollationForActiveSearchArTerms`. On MySQL it alters `active_search_ar_terms.term` to `utf8mb4_bin` (preserving column length and `null: false`), skips cleanly if the table/column is missing or already `utf8mb4_bin` (idempotent), and raises `ActiveRecord::IrreversibleMigration` on `down`. On SQLite and PostgreSQL both `up` and `down` are no-ops. Added `DummyIntegrationTest` coverage for the generator and `test/upgrade_migration_test.rb` covering the full MySQL `utf8mb4_0900_ai_ci` -> `utf8mb4_bin` upgrade (confirming collision before upgrade, idempotent re-run, preserved unique index, distinct `か`/`が` and `café`/`cafe` indexing/search, and irreversible `down`) plus non-MySQL no-op verification.
2. **Bounded SQLite busy retry budget**: Separated SQLite busy retries from `MAX_WRITE_RETRIES` (3, still used only for `RecordNotUnique` and `Deadlocked`). `with_write_retry` now retries `ActiveRecord::StatementTimeout` wrapping `SQLite3::BusyException` within a bounded `SQLITE_BUSY_RETRY_BUDGET = 2.0` s monotonic elapsed budget (`SQLITE_BUSY_INITIAL_BACKOFF = 0.01` s doubling up to `SQLITE_BUSY_MAX_BACKOFF = 0.25` s), sleeping outside any savepoint/transaction and raising immediately once the remaining budget hits zero (including when a single wait exceeds 2.0 s under a longer connection `timeout`). Added `test/concurrency_test.rb` coverage with a real `BEGIN IMMEDIATE` holder and `timeout: 20` ms pool config (300 ms lock succeeds; lock held past budget raises `ActiveRecord::StatementTimeout` wrapping `SQLite3::BusyException` at ~2.02 s with zero leftover rows), and expanded `test/coverage_test.rb` to prove busy retries exceed `MAX_WRITE_RETRIES` without consuming it.
   - Notable finding during testing: Active Record 8.1 / `sqlite3 2.10.2` configures `raw_connection.busy_handler_timeout = @config[:timeout]` in `configure_connection` (leaving `PRAGMA busy_timeout` at `0`) and reconnects on `StatementTimeout`, resetting any ad-hoc `PRAGMA busy_timeout` or `busy_handler_timeout=` change back to the pool's `@config[:timeout]`. The contention tests therefore establish the pool with `timeout: 20`.
3. **README caveat precision**: Updated `README.md` to distinguish fresh MySQL installs from existing installs (upgrade generator + reindex guidance), specify the exact SQLite busy retry budget / backoff / failure mode / recommended `timeout`, document the MySQL `REPEATABLE-READ` stale `document_frequency` recovery condition (a later write from a fresh snapshot; stale-snapshot writers can preserve or reintroduce it), add the PostgreSQL outer-transaction `PG::TRDeadlockDetected` caveat, and state clearly that MariaDB, older PostgreSQL/MySQL versions, multi-process deployments, and PostgreSQL/MySQL benchmarks are untested.

### Final box verification (Oracle box, Ruby 4.0.10, Rails 8.1.4.1)

Synced via tarball (`lib/generators/active_search_active_record/upgrade`, `lib/active_search_active_record/adapter.rb`, `test/dummy_integration_test.rb`, `test/upgrade_migration_test.rb`, `test/concurrency_test.rb`, `test/coverage_test.rb`, `README.md`; `Gemfile`/`Gemfile.lock` untouched).

Commands:

```sh
bundle exec rake test
ASAR_TEST_DB=postgresql DATABASE_URL="postgresql://asar:asar_test_pw@127.0.0.1:55440/asar_test" bundle exec rake test
ASAR_TEST_DB=mysql2 DATABASE_URL="mysql2://asar:asar_test_pw@127.0.0.1:33340/asar_test" bundle exec rake test
```

| Database | Result | Duration | Skips |
| --- | --- | ---: | --- |
| SQLite | 65 runs, 566 assertions, 0 failures, 0 errors, 1 skip | 8.39 s | MVCC prior-snapshot test |
| PostgreSQL 16.16 (`asar-pg`) | 65 runs, 553 assertions, 0 failures, 0 errors, 2 skips | 9.59 s | 2 SQLite busy-lock tests |
| MySQL 8.0.46 (`asar-mysql`) | 65 runs, 559 assertions, 0 failures, 0 errors, 2 skips | 12.98 s | 2 SQLite busy-lock tests |

Throwaway containers `asar-pg` and `asar-mysql` were stopped and removed via `trap EXIT`; `sudo docker ps -a --filter 'name=^asar-'` returned empty. Other project containers (`gj-pg`, `mm-src`, `mm-tgt`, etc.) were not touched.

## 2026-12-19 — 0.1.0 alpha release preparation

- Prepared gem for public release as `0.1.0` (alpha) without creating the GitHub repo, pushing, or publishing.
- **Packaging hygiene**: Bumped `ActiveSearchActiveRecord::VERSION` from `0.1.0.pre` to `0.1.0`. Updated `active_search-active_record.gemspec` authors/email (`yppp` / `yppp@users.noreply.github.com`), summary/description (alpha status, ordinary AR tables, CJK bigram tokenization, BM25), homepage, and metadata URIs (`homepage_uri`, `source_code_uri`, `changelog_uri`, `bug_tracker_uri`) pointing at `https://github.com/yppp/active_search-active_record`. Restricted `spec.files` to `lib/**/*`, `LICENSE`, `README.md`, and `CHANGELOG.md` (excluding working docs `BRIEF.md`, `CONTINUATION*.md`, `OPTIMIZE.md`, `NOTES.md`, plus `test/`, `bench/`, `Gemfile*`, `Rakefile`). Confirmed `.gitignore` already exists and ignores `*.gem`, `.bundle/`, `pkg/`, `tmp/`, and SQLite files. Fixed working-tree file permissions (`chmod 644` on `CHANGELOG.md` and upgrade generator files) to clear world-readable warnings from `gem build`.
- **CHANGELOG.md**: Added `0.1.0 (alpha) - 2026-12-19` entry summarizing features, verified databases (SQLite 3.54.1, PostgreSQL 16.16, MySQL 8.0.46), and known limitations/caveats.
- **README.md**: Rewrote lead positioning around the gap filled (no external search engine or native FTS5/`tsvector`/`FULLTEXT`, Japanese/CJK bigrams from the start, ordinary tables portable across SQLite/PostgreSQL/MySQL with caller-transaction participation for direct writes). Verified `rails-active_search` `0.1.0` `lib/` matches commit `1fb3967` identically (`diff -ru` empty) and updated the upstream link to `https://github.com/basecamp/rails-active_search`. Verified `config/search.yml` top-level store options (`field_weights`) against `rails-active_search`'s `apply_store_config` and kept all benchmark numbers (including Japanese compound-term p50 `611.143 ms`) and caveats.
- **Gemfile / Gemfile.lock & CI**: Switched `Gemfile` from `path: "../rails-active_search-ref"` to `gem "rails-active_search", ">= 0.1.0"` and updated `Gemfile.lock` via `bundle install` on the Oracle box (includes `rails-active_search 0.1.0`, `pg 1.7.1`, `mysql2 0.5.7` with checksums). Added `.github/workflows/ci.yml` with `sqlite`, `postgresql` (`postgres:16`), and `mysql` (`mysql:8.0`) service jobs across Ruby `3.3`, `3.4`, and `4.0` (matching `required_ruby_version >= 3.2` and Rails `>= 8.1`), using `ASAR_TEST_DB` / `DATABASE_URL`. Only Ruby `4.0.10` was executed during this prep; Ruby `3.3`/`3.4` have not yet run in CI.
- **Verification**:
  - `ruby -ryaml` lint on `.github/workflows/ci.yml`: OK (`sqlite, postgresql, mysql`).
  - `gem build active_search-active_record.gemspec` (locally on Ruby 3.2.3 and on Oracle box Ruby 4.0.10): succeeded, 15 packaged files, zero working docs leaked.
  - Oracle box (`bundle install` + `bundle exec rake test`, Ruby 4.0.10, Rails 8.1.4.1, `rails-active_search 0.1.0` from RubyGems): `65 runs, 566 assertions, 0 failures, 0 errors, 1 skips` (8.366 s; 1 expected MVCC prior-snapshot skip on SQLite).

