# Changelog

All notable changes to `active_search-active_record` are documented in this file.

## 0.1.0 (alpha) - 2026-12-19

Initial alpha release of `active_search-active_record`, an adapter for
[`rails-active_search`](https://github.com/basecamp/rails-active_search)
(tested against commit `1fb3967`) that stores the inverted index in four
ordinary Active Record tables (`active_search_ar_documents`,
`active_search_ar_terms`, `active_search_ar_postings`, and
`active_search_ar_field_values`).

Active Search itself and this adapter are alpha software; the adapter contract
and internal table layout may change before 1.0.

### Features

- **No external search engine or native full-text index required**: works without
  Elasticsearch, OpenSearch, SQLite FTS5, PostgreSQL `tsvector`/GIN, or MySQL
  `FULLTEXT`.
- **Portable inverted index schema**: `active_search_active_record:install`
  generator creates four standard tables with indexes and automatically sets
  `collation: "utf8mb4_bin"` on `active_search_ar_terms.term` for fresh MySQL
  installs so kana and accented variants (e.g. `か`/`が`, `café`/`cafe`) do not
  collide.
- **Bundler auto-require shims**: ships both
  `lib/active_search-active-record.rb` and `lib/active_search/active_record.rb`
  requiring `active_search_active_record` so `Bundler.require` loads the
  Railtie and registers the `:active_record` adapter automatically.
- **MySQL collation upgrade generator**: `active_search_active_record:upgrade`
  generator emits an idempotent migration (`UseUtf8mb4BinCollationForActiveSearchArTerms`)
  to convert MySQL `utf8mb4_0900_ai_ci` installs to `utf8mb4_bin` (no-op on
  SQLite and PostgreSQL; irreversible on `down`).
- **CJK and Latin tokenization**: Unicode NFKC normalization and downcasing;
  Latin/digit word tokens (preserving internal `.`, `_`, and `-` between
  alphanumerics); Hiragana, Katakana, Han, and Hangul unigrams and bigrams so
  single-character and multi-character CJK queries work out of the box.
- **BM25 relevance scoring**: per-field length normalization and configurable
  `field_weights` in `config/search.yml`, with cached average field lengths
  invalidated on writes, deletes, flushes, and drops.
- **Query features**: intra-clause AND semantics for multi-term chunks (with
  `operator: :or` between clauses), quoted phrase queries, Latin prefix
  queries (`prog*`), field restrictions, `hit_fields` projection, filtering
  (scalars, arrays, ranges, missing values, negated conditions, `filter_any`),
  sorting, pagination, and HTML-escaped highlighting with word/character
  snippets and custom per-field markers.
- **Transaction and write safety**: direct adapter writes participate in the
  caller's Active Record transaction (`has_search` callbacks still run after
  commit). Bulk batching uses 500-row insert chunks, deterministic row locking,
  in-place document replacement, up to 3 retries for
  `RecordNotUnique`/`Deadlocked`, a bounded 2.0 s retry budget for SQLite
  `BusyException` wrapped in `ActiveRecord::StatementTimeout`, and a locking
  re-read fallback for missing term rows under MySQL `REPEATABLE-READ`.
- **Missing-table guard**: `observe_index`, writes, deletes, and flushes fail
  with an actionable `ActiveRecord::StatementInvalid` message when tables have
  not been migrated.

### Supported and verified databases

Verified with the full test suite and multi-connection same-document concurrency
tests on Ruby 4.0.10 and Rails/Active Record 8.1.4.1:

- **SQLite** (3.54.1, `sqlite3` 2.10.2) — 67 tests, 1 expected skip (MVCC prior-snapshot test)
- **PostgreSQL 16** (16.16, `pg` 1.7.1) — 2 expected skips (SQLite busy-lock tests)
- **MySQL 8** (8.0.46, `mysql2` 0.5.7) — 2 expected skips (SQLite busy-lock tests)

### Known limitations and caveats

- **Performance ceiling**: BM25 scoring and phrase/highlight processing run in
  Ruby and scale with the candidate set. In the 10,000-document synthetic
  SQLite benchmark (`DOCUMENT_COUNT=10000 QUERY_RUNS=20`, Ruby 4.0.10, Rails
  8.1.4.1, SQLite 3.54.1), indexing ran at 308.4 docs/sec (32.431 s),
  English term (`english_term_0042`, 524 matches) p50 was 25.392 ms, distinct
  Japanese term (`山県`, 593 matches) p50 was 28.362 ms, 4-char Japanese
  compound (`全文検索`, 1,966 matches) p50 was 106.825 ms, high-frequency term
  (`検索`, 3,216 matches) p50 was 136.751 ms, phrase (`"english_term_0042
  english_term_0043"`, 0 matches) p50 was 26.630 ms, and filter-only (4,990
  matches) p50 was 220.737 ms. Benchmarks have only been measured on SQLite.
- **Filter-only queries** scan document and EAV field-value rows rather than
  compiling all predicates into a single SQL query.
- **Missing search features**: no stemming, synonyms, typo tolerance, fuzzy
  matching, aggregations, grouping, or autocomplete.
- **Single connection / shared tables**: uses the application's primary Active
  Record connection; routing values are accepted but ignored; all indexes share
  the same four tables (`index_prefix` prefixes stored `index_name` values).
  Term rows remain after their `document_frequency` reaches zero.
- **SQLite contention**: configure a connection `timeout` (Rails defaults to
  5000 ms). Busy retries use a bounded 2.0 s monotonic budget (10 ms initial
  backoff, doubling up to 250 ms); generic `StatementTimeout` errors are not
  retried.
- **MySQL `REPEATABLE-READ`**: `recompute_all_frequencies` uses a plain
  `SELECT DISTINCT`, so a writer inside an outer transaction with an earlier
  snapshot can temporarily write a stale `document_frequency` until a later
  write runs from a fresh snapshot. Existing pre-`utf8mb4_bin` installs must
  run `active_search_active_record:upgrade` and reindex if collisions occurred.
- **PostgreSQL outer-transaction deadlock**: a real `PG::TRDeadlockDetected`
  inside a caller's outer transaction aborts the whole transaction block rather
  than only the adapter's savepoint; retries recover cleanly at top-level
  transactions.
- **Untested environments**: MariaDB, older PostgreSQL/MySQL versions, and
  multi-process deployments have not been tested.
