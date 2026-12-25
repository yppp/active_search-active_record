# Changelog

All notable changes to `active_search-active_record` are documented in this file.

## Unreleased

### Tests & CI

- **MariaDB 10.11 collation compatibility in `UpgradeMigrationTest`**: select
  `utf8mb4_0900_ai_ci` when available (preserving existing MySQL 8.0+ and
  MariaDB 11.4 coverage) and fall back to `utf8mb4_general_ci` when
  `utf8mb4_0900_ai_ci` is absent (as on MariaDB 10.11).
- **Expanded CI database matrix**: added Ruby `4.0` jobs for PostgreSQL 14,
  PostgreSQL 15, MariaDB 10.11, and MariaDB 11.4 alongside the existing 12 jobs
  (SQLite, PostgreSQL 16, and MySQL 8 across Ruby `3.2`–`4.0`).

### Documentation

- Updated the `README.md` database support matrix and Non-goals caveats to
  reflect empirical verification of PostgreSQL 14–16, MySQL 8.0+ (measured on
  8.0.29 and CI's `mysql:8.0`), MariaDB 10.11, and MariaDB 11.4, and documented
  the MariaDB `innodb_snapshot_isolation=ON` (default in 11.6+)
  outer-transaction error 1020 caveat.

## 0.2.3 (alpha) - 2026-12-25

### Fixes

- **Unicode whitespace clause splitting in `QueryParser#parse`**: replaced
  `remaining.split(/\s+/)` with `remaining.split(/[[:space:]]+/)` so fullwidth
  space (`U+3000`), NBSP (`U+00A0`), and other Unicode whitespace separate
  clauses consistently with `Tokenizer` and ActiveSupport `present?`, preserving
  `operator: :or` semantics and trailing-`*` prefix detection.
- **Over-eager NFKC cluster merging in `Adapter::Highlighting`**: split
  `U+0E33` (`ำ`), `U+0EB3` (`ຳ`), `U+FF9E` (`ﾞ`), and `U+FF9F` (`ﾟ`) out of
  Ruby's `\X` grapheme clusters before applying NFKC join rules, checked raw
  `cluster` for combining marks, and restricted halfwidth dakuten/handakuten
  (`U+FF9E`/`U+FF9F`) merging to composable kana bases so they no longer merge
  into preceding ASCII, CJK, whitespace, or emoji characters; also stripped
  empty marker pairs in `balance_markers` so `word_snippet` never emits empty
  `<mark></mark>`.
- **Sub-microsecond `datetime` equality and range filtering**: truncated
  `Time`/`DateTime` (including `ActiveSupport::TimeWithZone`) values to
  microseconds consistently with `datetime(6)` storage and `iso8601(6)`
  serialization across `Adapter::Writing#field_value_attributes` and
  `Adapter::QueryBuilding#value_match?` / `range_match?`.
- **MySQL 64-bit `float_value` (`DOUBLE`) and `utf8mb4_bin` `document_id`**:
  updated the install generator template and test schema to use `limit: 53`
  (`DOUBLE`) on `active_search_ar_field_values.float_value` and
  `collation: "utf8mb4_bin"` on `active_search_ar_documents.document_id` on
  MySQL, added the idempotent
  `UpgradeActiveSearchActiveRecordMysqlFloatAndDocumentId` migration to the
  upgrade generator (no-op on SQLite/PostgreSQL; irreversible on `down`), and
  updated `Adapter::Writing#replace_documents` to raise an actionable
  `ActiveRecord::StatementInvalid` (wrapped in `ActiveSearch::AdapterError`)
  before `upsert_documents` instead of an uncaught `KeyError` when a
  `document_id` collation collision occurs.
- **Lock existing postings before computing `document_frequency` deltas under `REPEATABLE READ`**:
  replaced the non-locking `Models::Posting.distinct` read in
  `Adapter::Writing#replace_documents` and `remove_documents` with a locking read
  (`locked_posting_term_pairs`, using `Models::Posting.order(:id).lock` and
  `.uniq` without `DISTINCT` for PostgreSQL compatibility). On MySQL 8.0, a
  concurrent writer whose `REPEATABLE READ` snapshot was already opened (for
  example by ActiveRecord's `information_schema` queries after a cleared schema
  cache, or by an earlier `SELECT` in a caller's transaction) previously missed
  committed postings, deleted them without decrementing their old terms, and
  double-incremented `document_frequency` on shared terms.

## 0.2.2 (alpha) - 2026-12-20

### Features

- **Searchable emoji grapheme clusters**: indexed `\X` emoji clusters matching
  `Extended_Pictographic` + `Emoji`, two-character regional-indicator flags, and
  `[0-9#*]\uFE0F?\u20E3` keycap sequences as single-position tokens in
  `Tokenizer` (`tokenize`, `tokenize_from`, `tokenize_elements`, `query_units`)
  and counted each emoji cluster as `1` in `field_length`. Keeps ZWJ sequences,
  skin-tone modifiers, variation selectors, flags, and keycaps intact as single
  tokens and uses **exact-cluster matching** (`👍` does not match `👍🏽`, `👨`
  does not match `👨‍👩‍👧‍👦`, and `❤` does not match `❤️`; NFKC normalizes fullwidth
  keycaps like `１️⃣` to `1️⃣`). Updated `QueryParser#parse` to keep emoji clauses
  exact when followed by trailing `*` (e.g. `🔥*`, `1️⃣*`, `ruby🔥*`) and updated
  `Adapter::Highlighting` to highlight emoji with exact multi-codepoint offsets
  and slice `character_snippet` by `\X` grapheme cluster (keeping markers
  separate so they cannot merge with adjacent combining marks).

### Fixes

- **Scalar `datetime` equality filters**: replaced `Array(...)` with
  `Array.wrap(...)` in both `Adapter::QueryBuilding#condition_match?` and
  `Adapter::Writing#field_values_for` so `Time` values are not expanded via
  `Time#to_a` (fixes scalar `datetime` equality filters and scalar `Time`
  writes to `multiple: true` `datetime` fields).
- **Missing-value filters on `boolean: false`**: fixed
  `condition_match?` to check presence without `Enumerable#any?` on `[false]`,
  so `filter(field: nil)` excludes `false` documents and `reject(field: nil)`
  keeps them.
- **Zero-token non-empty queries**: tracked query presence on
  `Adapter::QueryPlan` (`has_query`) so non-empty queries that yield zero
  tokens (e.g. `"???"`, `'""'`, `"*"`, `"+++"`) return zero matches instead of
  every document in the index.
- **Non-Latin, non-CJK Unicode tokenization and highlighting**: broadened
  `Tokenizer` word runs and `Highlighting#mark_matches` boundaries from
  `\p{Latin}` to non-CJK Unicode letters, combining marks, and digits
  (excluding Japanese non-script marks such as `ー` U+30FC), enabling scripts
  such as Cyrillic, Greek, Arabic, Hebrew, Devanagari, and Thai.
- **BM25 length normalization (`avgdl`)**: keyed `average_lengths` by String
  field name to match `score_documents` lookups on posting field names instead
  of falling back to `1.0` and inverting rankings.
- **Empty `[]` collections on `multiple: true` fields**: stored a presence
  marker row (`value_type: "empty"`) in `active_search_ar_field_values` when a
  `multiple: true` field is indexed as `[]`, so `filter(field: nil)` excludes
  `[]` documents and `reject(field: nil)` keeps them while `hit.fields` stays
  `[]`. No schema migration is required (reindex existing documents that have
  `[]` if you need missing-value filters to distinguish them from `nil`).
- **Highlighting NFKC normalization, word boundaries, and `word_snippet`**:
  grouped `\X` grapheme clusters and trailing combining/modifier/Hangul Jamo
  marks before NFKC normalization in `normalize_with_offsets` so NFD Latin and
  decomposed kana (e.g. `cafe\u0301`, `か\u3099い`, `は\u309Aん`, `ｶ\uFF9E`)
  highlight accurately; switched `mark_matches` to scan with
  `Tokenizer::RUN_PATTERN` so `foo-bar`, `foo.bar`, and `foo_bar` are not
  partially marked for `"foo"`; switched `word_snippet` to `marked.split` and
  shifted the window start back near end-of-text to honor the requested word
  count.
- **Prefix query tokenization (including multi-character CJK prefixes)**:
  updated `QueryParser#parse` to strip repeated trailing `*`, route prefix
  inputs through `Tokenizer.query_units`, and require preceding units as exact
  terms while matching the last unit as a prefix within the same clause (fixing
  `foo**`, `(prog*`, `ruby/prog*`, and 3+ character CJK prefixes such as
  `全文検索*`).
- **Clause- and phrase-position-scoped scoring and highlighting**: computed
  per-document, per-field matched clauses and phrase token positions once via
  `matched_postings_for` and reused them across `score_documents` and
  `preload_matched_terms`, preventing unmatched `operator: :or` clause
  fragments and solo phrase tokens from inflating BM25 scores or highlights.
- **`Array` of `String` text fields**: tokenized string arrays with a
  1-position gap between elements in `replace_documents`, `field_lengths`, and
  `highlights_for` so phrases do not span elements while counting only real
  tokens in field length (note: `rails-active_search` `0.1.0` currently
  restricts `multiple: true` in `define_index` to `integer`, `string`, and
  `datetime` and validates scalar text fields).
- **`nil` elements in `multiple: true` arrays**: compacted `nil` elements in
  `field_values_for` (falling through to the `"empty"` presence marker when
  all elements are `nil`) instead of coercing them to `""`/`0`/`0.0`/`nil` or
  raising `NoMethodError` on `:date`/`:datetime`.
- **Upgrade migration multi-DB backfill and MySQL downgrade safety**: routed
  `UpgradeActiveSearchActiveRecordSchema#backfill_index_stats` inserts through
  the migration's `connection` instead of an anonymous `ActiveRecord::Base`
  subclass, and checked `MAX(OCTET_LENGTH(...))` across all MySQL
  `MEDIUMTEXT` columns before issuing any `change_column` DDL on `down`.
- **Concurrent delete-race retry and deterministic lock ordering**: detected
  rows deleted between stub insert and lock in `replace_documents` (raising
  retryable `ActiveRecord::Deadlocked` instead of unretried `KeyError`),
  locked documents in global `id`-ascending order across multi-chunk batches,
  and consolidated `flush` so all `Document` rows are locked before applying
  net `Term` and `IndexStat` deltas once.
- **Minor defensive guards**: clamped negative `offset`/`limit` to `0`,
  returned `""` from `word_snippet`/`character_snippet` for non-positive
  sizes, and guarded `score_documents` against `nil` `field_lengths_json`.
- **Unbounded `limit: nil` pagination**: checked `raw_query.limit.nil?` before
  `respond_to?(:to_i)` in `Adapter::QueryBuilding#execute_query` so `limit: nil`
  returns all results after `offset` instead of coercing to `0` while keeping
  upstream `LIMIT_UNSET` sentinel handling intact.
- **Embedded marker token boundaries during highlighting**: kept
  `\uE000`/`\uE001` as non-word separators during normalization and scanning in
  `Adapter::Highlighting#mark_matches` and stripped them only while assembling
  output so tokens and phrase positions stay aligned with `Tokenizer.tokenize`.
- **Missing-tables guard on `search`**: called `ensure_tables_exist!` at the
  start of `Adapter::QueryBuilding#execute_query` so missing tables raise the
  documented error with `missing_index?(error) == true` consistently with write
  and schema operations.
- **Multi-chunk `REPEATABLE-READ` document locking**: updated
  `Adapter::Writing#lock_document_rows` to re-read missing `document_id`s with
  `.order(:id).lock` (matching `term_ids_for`) before locking in global `id`
  order so concurrently committed rows are observed under snapshot isolation.
- **Non-negative BM25 IDF under drifted stats**: used
  `effective_count = [ count, document_frequency ].max` in
  `Adapter::Scoring#score_documents` so concurrent deletes or drifted stats
  cannot produce negative IDF scores or invert term-frequency rankings.
- **Standalone combining marks and IVS/SVS variation selectors**: split
  `Tokenizer::NON_CJK_WORD_CHAR` into `NON_CJK_BASE_CHAR` followed by optional
  non-variation-selector `NON_CJK_MARK` (`\p{M}`) so standalone combining marks
  and variation selectors (e.g. `\u0301`, `\uFE0F`, `\u{E0100}`, `★\uFE0F`)
  produce no tokens while NFD text (`cafe\u0301`, `x\u0301`, `हिन्दी`) and
  `a\u20E3` stay intact; stripped variation selectors inside non-emoji CJK
  runs (preserving bigrams and `field_length` for IVS/SVS text like
  `葛\u{E0100}飾`) with offset mapping in `Adapter::Highlighting#mark_matches`
  and aligned trailing-token prefix detection in `QueryParser#parse`. Emoji
  clusters continue to preserve their variation selectors verbatim.
- **Hangul compatibility/halfwidth jamo NFKC composition in highlighting**:
  updated `Adapter::Highlighting#normalize_with_offsets` to compose Hangul
  `L + V` and `LV + T` pairs across grapheme clusters after per-cluster NFKC
  normalization (and match combining marks / halfwidth dakuten on normalized
  cluster output), fixing missing highlights and phrase position drift for
  compatibility, halfwidth, and circled Hangul jamo (e.g. `\u1100\u314F ruby`,
  `\u3131\u314F\u3133`, `\u1100\uFFC2`, `\uAC00\uFFA3`, `\u3260\u314F`) without
  swallowing non-composable trailing jamo.

## 0.2.1 (alpha) - 2026-12-20

Alpha patch release widening `required_ruby_version` to match upstream
`rails-active_search` (`0.2.0` was published requiring Ruby `>= 3.3`).

- Lowered `required_ruby_version` from `>= 3.3` to `>= 3.2` so this adapter
  does not narrow upstream `rails-active_search`'s supported Ruby range.
- Added Ruby `3.2` to the CI matrix for SQLite, PostgreSQL 16, and MySQL 8
  (alongside `3.3`, `3.4`, and `4.0`).

## 0.2.0 (alpha) - 2026-12-20

Alpha release updating the schema for smaller indexes, incremental cross-process
BM25 statistics, and MySQL `MEDIUMTEXT` storage, along with an adapter module
refactor and an idempotent upgrade generator for `0.1.0` installs.

### Schema and upgrade path

- **Replaced unused typed `field_values` indexes**: replaced the six
  `[field, <type>_value, document_row_id]` indexes on
  `active_search_ar_field_values` with a single `[document_row_id, field]`
  index matching actual write/delete and Ruby-side filter lookups.
- **Incremental per-index BM25 statistics**: added
  `active_search_ar_index_stats` (maintained inside the write transaction with
  stub-row locking and exact replace/remove deltas) to replace the `O(N)`
  `field_lengths_json` full-table scan and per-adapter in-memory cache,
  eliminating cross-process staleness and the scoring `COUNT(*)` query on
  documents.
- **MySQL `MEDIUMTEXT` columns**: set `limit: 16_777_215` conditionally on
  MySQL for `fields_json`, `field_lengths_json`, and `positions_json` to avoid
  64 KB strict-mode truncation errors (SQLite/PostgreSQL schemas unchanged).
- **Schema upgrade migration for `0.1.0` installs**: extended
  `active_search_active_record:upgrade` with
  `UpgradeActiveSearchActiveRecordSchema` (emitted alongside
  `UseUtf8mb4BinCollationForActiveSearchArTerms`) to idempotently swap
  `field_values` indexes, create and backfill `active_search_ar_index_stats`
  from existing documents, and widen MySQL `TEXT` columns to `MEDIUMTEXT`
  (preserving `LONGTEXT` if already wider; refusing irreversible `down` when
  any row exceeds 65,535 bytes).

### Architecture and cleanup

- **Connection routing**: routed all connection, table-existence, and
  `sanitize_sql_like` calls through `Models::Base` and derived table names
  from the model classes; documented `Models::Base.connects_to` /
  `establish_connection` and `table_name` overrides in `README.md`.
- **Adapter refactor**: split `adapter.rb` into `Adapter::Writing`,
  `Adapter::QueryBuilding`, `Adapter::Scoring`, and `Adapter::Highlighting`,
  and unified term/posting resolution across candidate lookup, BM25 scoring,
  and highlighting via `resolve_query_terms` / `fetch_postings`.
- **Dead code and duplication removal**: removed unreachable `score_for`,
  `QueryPlan#query`, `Models::FieldValue#typed_value`, unused associations
  (keeping `Posting.belongs_to :term`), unused `Token#kind`/`#length` and
  `Clause#source`, ignored `fields` argument in `field_weight`, and duplicate
  hit projection / type casting handled by upstream `Base#search` and
  `ActiveSearch::Results`; reused deserialized fields during highlighting.
- **Docs and tests**: fixed integer assertion (`0.0` → `0`) in
  `test/adapter_test.rb`, fixed expected `average_lengths` value (`1.0` → `0.0`)
  for a zero-length field in `test/coverage_test.rb`, removed stale
  `recompute_all_frequencies` reference, synced `0.1.0` benchmark figures, and
  recorded updated 10k SQLite measurements in `README.md` (file size 37.3 MB →
  33.2 MB; single `add`/`replace`/`remove` 7.46 / 6.04 / 2.96 ms; write →
  search first-search latency 60.563 ms → 26.996 ms; batch 338.0 docs/sec;
  English term p50 25.036 ms, filter-only p50 223.603 ms).

### Upgrading from 0.1.0

1. Update your `Gemfile` to `gem "active_search-active_record", "~> 0.2.0"`
   and run `bundle update active_search-active_record`.
2. Run `bin/rails generate active_search_active_record:upgrade` and
   `bin/rails db:migrate`. No reindex is required for the schema changes
   (reindex only if fixing prior MySQL collation collisions).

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
  8.1.4.1, SQLite 3.54.1), batch indexing (`flush_batch`) ran at 344.8 docs/sec
  (29.001 s), English term (`english_term_0042`, 524 matches) p50 was
  28.476 ms, distinct Japanese term (`山県`, 593 matches) p50 was 31.601 ms,
  4-char Japanese compound (`全文検索`, 1,966 matches) p50 was 118.178 ms,
  high-frequency term (`検索`, 3,216 matches) p50 was 164.791 ms, phrase
  (`"english_term_0042 english_term_0043"`, 0 matches) p50 was 3.708 ms,
  text + filter (`english_term_0042`, `account_id: 1..50`, 252 matches) p50 was
  25.942 ms, and filter-only (4,990 matches) p50 was 261.947 ms. Benchmarks
  have only been measured on SQLite.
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
- **MySQL `REPEATABLE-READ`**: `document_frequency` updates use incremental
  atomic SQL deltas (`document_frequency + delta` / `- delta`) sorted by
  `term_id`, and `term_ids_for` re-reads missing terms with a locking read.
  Calling the adapter inside an outer transaction that already established a
  snapshot can still observe stale posting rows when computing old-term deltas
  for a document modified elsewhere before the lock. Existing
  pre-`utf8mb4_bin` installs must run `active_search_active_record:upgrade`
  and reindex if collisions occurred.
- **PostgreSQL outer-transaction deadlock**: a real `PG::TRDeadlockDetected`
  inside a caller's outer transaction aborts the whole transaction block rather
  than only the adapter's savepoint; retries recover cleanly at top-level
  transactions.
- **Untested environments**: MariaDB, older PostgreSQL/MySQL versions, and
  multi-process deployments have not been tested.
