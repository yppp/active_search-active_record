# Active Search Active Record adapter

`active_search-active_record` is an **alpha** adapter (`0.2.3`) for
[`rails-active_search`](https://github.com/basecamp/rails-active_search) that
fills the gap between "no search" and "run a search server or maintain
database-specific full-text extensions":

- **No external search engine and no database-native full-text feature
  required**: does not use Elasticsearch, OpenSearch, SQLite FTS5, PostgreSQL
  `tsvector`/GIN, or MySQL `FULLTEXT`.
- **Japanese and CJK searchable from the start**: Unicode NFKC normalization
  with CJK unigram/bigram tokenization means two-character terms like `検索`
  (and single-character CJK queries) work out of the box without extra
  tokenizers or extensions.
- **One portable schema across SQLite, PostgreSQL, and MySQL**: the inverted
  index lives in five ordinary Active Record tables, so queries behave the same
  across all three databases and direct adapter writes participate in the
  caller's Active Record transaction.

> **Alpha status:** Both `rails-active_search` and this adapter are alpha
> software. This release is verified against `rails-active_search` `0.1.0`
> (commit `1fb3967`). The adapter contract and internal table layout may change
> before `1.0`.

## Installation

Requires Ruby `>= 3.2` and Rails / Active Record `>= 8.1` (matching
`rails-active_search`).

Add `rails-active_search` and `active_search-active_record` to your `Gemfile`:

```ruby
gem "rails-active_search", ">= 0.1.0", "< 1.0"
gem "active_search-active_record", "~> 0.2.0"
```

Run `bundle install`, then generate and run the migration:

```sh
bin/rails generate active_search_active_record:install
bin/rails db:migrate
```

On MySQL, fresh installs created by the install generator automatically set
`collation: "utf8mb4_bin"` on both `active_search_ar_documents.document_id` (so
case-distinct IDs such as `"abc"` and `"ABC"` do not collide) and
`active_search_ar_terms.term` (so kana and accented variants such as `か`/`が`
and `café`/`cafe` do not collide in the unique term index), `limit: 53`
(`DOUBLE`) on `active_search_ar_field_values.float_value` (matching SQLite and
PostgreSQL 64-bit floats), and `limit: 16_777_215` (`MEDIUMTEXT`) on
`fields_json`, `field_lengths_json`, and `positions_json`.

### Upgrading from 0.1.0

Update your `Gemfile` to `gem "active_search-active_record", "~> 0.2.0"`, run
`bundle update active_search-active_record`, then generate and run the upgrade
migrations:

```sh
bin/rails generate active_search_active_record:upgrade
bin/rails db:migrate
```

The upgrade generator emits three idempotent migrations:

- `UpgradeActiveSearchActiveRecordSchema` replaces the six typed
  `active_search_ar_field_values` indexes with `[document_row_id, field]`,
  creates and backfills `active_search_ar_index_stats` from existing
  `active_search_ar_documents` rows, and on MySQL widens `fields_json`,
  `field_lengths_json`, and `positions_json` from `TEXT` to `MEDIUMTEXT`
  (preserving `LONGTEXT` if already wider). Backfill inserts run through the
  migration's `connection` for multi-database setups. Rolling back reverses the
  index and table changes and validates all three MySQL `MEDIUMTEXT` columns
  before running any `TEXT` downgrade DDL (refusing to shrink if any row
  exceeds 65,535 bytes).
- `UseUtf8mb4BinCollationForActiveSearchArTerms` converts MySQL
  `active_search_ar_terms.term` to `utf8mb4_bin` if not already set (no-op on
  SQLite and PostgreSQL; irreversible on `down`).
- `UpgradeActiveSearchActiveRecordMysqlFloatAndDocumentId` converts MySQL
  `active_search_ar_documents.document_id` to `utf8mb4_bin` and widens
  `active_search_ar_field_values.float_value` from 32-bit `float(24)` to 64-bit
  `double` (`limit: 53`) if not already set (no-op on SQLite and PostgreSQL;
  irreversible on `down`).

No reindex is required for the schema changes (reindex only if fixing prior
MySQL collation collisions).

## Configuration

Configure the store in `config/search.yml`:

```yaml
development:
  adapter: active_record

test:
  adapter: active_record

production:
  adapter: active_record
  field_weights:
    title: 3.0
```

In a Rails application, Bundler loads the gem and registers the
`:active_record` adapter automatically. In a non-Rails process, `require
"active_search_active_record"` after loading `rails` (required by
`rails-active_search`); requiring it also calls
`ActiveSearchActiveRecord.register!`. Call `ActiveSearchActiveRecord.register!`
again only if you reset `ActiveSearch.configuration`.

## Minimal usage

Define the index in `config/search.rb`:

```ruby
ActiveSearch.define_index(:articles) do
  text :title
  text :content
  integer :account_id
  string :status
  float :price
  boolean :featured
  datetime :published_at
  date :published_on
end
```

Connect a model with `has_search`:

```ruby
class Article < ApplicationRecord
  has_search index: :articles
end
```

Search it through Active Search:

```ruby
results = Article.search("ruby programming").results
results.each do |article|
  puts "#{article.title} (#{article.hit.score})"
end
```

Japanese two-character terms work without any extra configuration:

```ruby
Article.search("検索").results
```

`has_search` callbacks run after the model transaction commits. A direct
adapter write inside an Active Record transaction participates in that
transaction: a rollback removes its document and postings, while a commit
makes the document searchable.

## How it works

The install generator creates five ordinary tables:

- `active_search_ar_documents` stores the external document id, serialized hit
  fields, and per-field lengths.
- `active_search_ar_terms` stores terms and document frequency.
- `active_search_ar_postings` stores term, field, frequency, and positions.
- `active_search_ar_field_values` stores typed filter and sort values in an
  entity-attribute-value layout.
- `active_search_ar_index_stats` stores incremental per-index document counts
  and per-field length sums/counts for BM25 scoring.

Text is normalized with Unicode NFKC and downcased. Non-CJK Unicode letter,
combining mark, and digit runs become word tokens (excluding Japanese
non-script marks such as `ー` U+30FC); `.`, `_`, and `-` remain inside a run
only when they occur between word characters. Hiragana, Katakana, Han, and
Hangul runs emit character unigrams and bigrams. A one-character CJK query
uses its unigram; a longer CJK query requires all of its bigrams. Emoji
grapheme clusters (`\X` clusters matching `Extended_Pictographic` and `Emoji`,
plus regional-indicator flag pairs and `[0-9#*]\uFE0F?\u20E3` keycap sequences)
are indexed as single tokens at their own positions, keeping ZWJ sequences,
skin-tone modifiers, variation selectors, flags, and keycaps intact. Emoji
matching is **exact-cluster**: skin-tone variants (`👍` vs `👍🏽`), ZWJ sequences
(`👨‍👩‍👧‍👦` vs `👨`), and variation-selector variants (`❤` vs `❤️`) are distinct
tokens (NFKC still normalizes fullwidth keycaps such as `１️⃣` to `1️⃣`, and
decomposes symbols like `™`, `‼`, `⁉`, and `ℹ`). Field length counts word
tokens, CJK characters, and emoji clusters (each emoji cluster counts as `1`),
not emitted CJK bigrams. When a
`text` field contains an `Array` of `String` elements, elements are tokenized
with a one-position gap so phrases do not span elements (virtual gaps are not
counted in field length; note that `rails-active_search` `0.1.0` currently
restricts `multiple: true` in `define_index` to `integer`, `string`, and
`datetime` and validates scalar text fields).

Text queries find candidates through the postings table and compute BM25
relevance in Ruby using incremental per-index statistics from
`active_search_ar_index_stats`, including per-field length normalization and
optional `field_weights`. Scores are ordered from highest to lowest; ties use
the document row id. Filter-only queries scan the index's documents and inspect
their field values.

## Query syntax

The default operator is AND across Unicode whitespace-separated clauses
(including fullwidth space `U+3000` and NBSP `U+00A0`). Within a
single unquoted multi-term chunk (such as a CJK run of two or more characters
or punctuation-split text like `ruby/rails`), every term is required;
`operator: :or` applies between clauses, not inside a chunk:

```ruby
Article.search("ruby rails")                 # both terms
Article.search("ruby rails", operator: :or)  # either term
Article.search("全文検索 python", operator: :or) # (全文 AND 文検 AND 検索) OR python
Article.search('"ruby programming"')         # consecutive terms in one field
Article.search('"全文 検索"')                  # preserves token positions across spaces
Article.search("prog*")                      # tokenizer-normalized prefix (LIKE wildcards escaped)
Article.search("全文検索*")                    # CJK bigrams + prefix on the final unit
Article.search("検索")                         # Japanese bigram
Article.search("検")                           # Japanese single-character query
Article.search("🔥")                           # exact emoji grapheme cluster
Article.search('"全文🔥検索"')                  # phrase positions include emoji
```

Empty quoted phrases (`""`) are ignored as clauses; if a non-empty query
produces zero tokens (for example `""`, `"???"`, `"*"`, or `"+++"`), it
returns zero matches rather than every document in the index. Blank or `nil`
queries remain filter-only scans. Prefix queries strip repeated trailing `*`
and pass the remainder through the tokenizer: preceding units in the same
chunk (for example `ruby/prog*` or `全文検索*`) are required as exact terms,
and the final unit uses prefix matching only when the normalized token ends
with a word or CJK character (a trailing `*` after an emoji, such as `🔥*` or
`1️⃣*`, is treated as an exact match).

Text search can be restricted to declared text fields (and BM25 scoring is
scoped to those fields):

```ruby
Article.search("ruby", fields: [ :title ])
```

Filtering and sorting support scalar values, arrays, ranges, missing values,
rejected conditions, `filter_any` groups, and `sort_by_relevance` (alone or
combined with field sorts). Missing values sort last on both `:asc` and
`:desc`. Multiple-value fields match when any element matches, including for
range filters.

Highlighting supports the default HTML markers, custom per-field markers,
`snippet: true` (defaults to 140 visible characters, safe for both English and
CJK), and word- or character-based snippets. Character snippets slice by `\X`
grapheme cluster and preserve highlight marker pairs instead of slicing inside
`<mark>` tags or multi-codepoint emoji clusters, raw `\uE000`/`\uE001`
characters are stripped before marking, NFD/NFKC and overlapping matches are
normalized and merged (preserving exact offsets for multi-codepoint emoji), word
boundaries match the tokenizer's word-run rules (so `foo-bar` is not partially
marked for `foo`), and only satisfied clauses and matched phrase positions
contribute to BM25 scores and highlights. A field with no matching text has no highlight entry.
Non-positive snippet sizes omit the highlight entry, and negative `offset` or
`limit` values are clamped to `0`.

## Benchmark and performance ceiling

One measured run used Ruby 4.0.10, Rails 8.1.4.1, and SQLite 3.54.1 with a
deterministic seed of `20260718`. The script indexed 10,000 mixed
Japanese/English documents in a **single `flush_batch` call** (not 10,000
individual `add` calls) and ran 20 timed searches of each query type after a
warmup.

Command:

```sh
DOCUMENT_COUNT=10000 QUERY_RUNS=20 bundle exec ruby bench/benchmark.rb
```

The corpus contains 2,000 English terms (`english_term_0000`..`english_term_1981`
plus 18 common English words) and 1,000 distinct Japanese terms (13 common terms
plus 987 unique 2-character CJK pairs) with a Zipf-like distribution. Each
document has 8–24 English terms and 3–12 Japanese terms in `content`, plus a
short `title`. The script prints flushed progress while indexing and after every
query.

| Measurement | Result |
| --- | ---: |
| Batch indexing (single 10k `flush_batch`) | 29.585 s |
| Batch indexing rate | 338.0 docs/sec |
| Documents | 10,000 |
| Terms | 3,068 |
| Postings | 404,605 |
| Field values | 40,000 |
| SQLite file size | 33,189,888 bytes |

Separate **single-document write** measurement against an existing 10,000-doc
SQLite index (5 runs each, median reported):

| Operation | Pre-0.1.0 (full recompute) | 0.2.0 (incremental deltas + indexed `field_values`) |
| --- | ---: | ---: |
| Single `add` | 1,007.4 ms | 7.46 ms |
| Single `replace` | 999.0 ms | 6.04 ms |
| Single `remove` | 987.3 ms | 2.96 ms |

Write → search cycle on the same 10,000-doc SQLite index (`add` a new document
then immediately search `english_term_0042`; 5 runs each, median reported):

| Phase | Pre-stats (`field_lengths_json` scan) | 0.2.0 (`active_search_ar_index_stats`) |
| --- | ---: | ---: |
| Write (`add`) | 5.981 ms | 7.347 ms |
| First search after write | 60.563 ms | 26.996 ms |
| Total write → search | 67.273 ms | 33.882 ms |

Query latency in milliseconds (after `IN (...)` chunking at `QUERY_CHUNK_SIZE = 400`,
unified term/posting resolution, and `[document_row_id, field]` index):

| Query | Matches | p50 | p95 |
| --- | ---: | ---: | ---: |
| Japanese term (`山県`) | 593 | 27.462 | 34.479 |
| Japanese compound (`全文検索`) | 1,966 | 109.372 | 145.407 |
| English term (`english_term_0042`) | 524 | 25.036 | 34.531 |
| Phrase (`"english_term_0042 english_term_0043"`) | 0 | 2.860 | 2.929 |
| Text + filter (`english_term_0042`, `account_id: 1..50`) | 252 | 22.830 | 23.862 |
| Filter only (`account_id: 1..50`) | 4,990 | 223.603 | 267.263 |
| High-frequency term (`検索`) | 3,216 | 139.265 | 158.931 |

Because BM25 scoring runs in Ruby, latency scales directly with candidate-set
size: selective terms stay around ~23–27 ms, while common terms and multi-bigram
queries matching thousands of documents grow into the 109–224 ms range. The
phrase query checks consecutive positions only after filtering to documents
containing all phrase terms (0 documents matched those two adjacent random
terms in this seed). These numbers are on SQLite only and are not a comparison
with a native full-text engine.

## Non-goals and unsupported behavior

This adapter is intentionally small and portable across SQLite, PostgreSQL, and
MySQL using ordinary Active Record tables. The limitations below are deliberate
or known constraints, not bugs:

### Search features not provided

- **No stemming, synonyms, typo tolerance, or fuzzy matching**: the adapter
  performs exact token matching after Unicode NFKC normalization and downcasing
  to avoid language dictionaries and external analyzers.
- **No aggregation or grouping**: result sets return matching hits and totals
  only, keeping the query path simple across three SQL dialects.
- **No autocomplete or suggest API**: there is no dedicated suggestion index or
  completion scorer beyond basic trailing-`*` prefix matching.
- **No geo search**: geographic distance filters and sorting are outside the
  scope of the five-table EAV schema.
- **No vector or semantic search**: the adapter uses an inverted index and BM25
  scoring only, with no embeddings or nearest-neighbor storage.
- **No native full-text engines or external search servers**: avoiding
  Elasticsearch, OpenSearch, SQLite FTS5, PostgreSQL `tsvector`/GIN, and MySQL
  `FULLTEXT` is the core premise of the gem.
- **No dictionary segmentation or script-specific folding for non-Latin,
  non-CJK scripts**: Cyrillic, Greek, Arabic, Hebrew, Devanagari, Thai, and
  similar scripts are indexed as whole word runs so the gem carries no language
  dictionaries (so unspaced scripts like Thai match space-delimited runs).

### Tokenization and query semantics

- **Exact-cluster emoji matching (no skin-tone, ZWJ, or variation-selector
  folding)**: each `\X` emoji cluster is indexed verbatim so distinct glyphs
  (`👍` vs `👍🏽`, `👨‍👩‍👧‍👦` vs `👨`, `❤` vs `❤️`) do not conflate; NFKC still
  normalizes fullwidth keycaps such as `１️⃣` to `1️⃣`.
- **Katakana long-vowel mark `ー` (U+30FC) is not tokenized**: intentional and
  covered by tests so Japanese non-script marks (along with combining
  dakuten/handakuten U+3099/U+309A and iteration marks) do not emit standalone
  word tokens.
- **Standalone combining marks and variation selectors produce no token**:
  combining marks only attach to a preceding base character; variation selectors
  (`\uFE00`–`\uFE0F`, `\u{E0100}`–`\u{E01EF}`) are stripped inside non-emoji CJK
  runs and excluded from non-CJK word tokens so they cannot create stray terms
  or split bigrams.
- **Prefix search semantics are limited to trailing `*` on the final token**:
  repeated trailing `*` are stripped and preceding units in the same chunk must
  match exactly (`ruby/prog*` requires `ruby` and prefix-matches `prog`);
  prefix matching runs only when the normalized token ends with a word or CJK
  character (so `🔥*` and `foo!\u0301*` match as exact terms), and CJK
  multi-character prefixes (`全文検索*`) match the final bigram with `LIKE`
  rather than unsegmented runs (leading or mid-token wildcards are not
  supported).
- **Non-empty queries producing zero tokens return zero matches**: inputs like
  `"???"`, `'""'`, `"*"`, or `"+++"` avoid accidentally returning every
  document, while blank or `nil` queries remain filter-only scans.
- **Highlighting and pagination edge cases**: fields with no matching text or
  non-positive snippet sizes omit the highlight entry, and negative `offset` or
  `limit` values are clamped to `0`.
- **Multiple-value text field support depends on upstream validation**: the
  adapter tokenizes `Array` of `String` text fields with a one-position gap, but
  `rails-active_search` `0.1.0` currently restricts `multiple: true` in
  `define_index` to `integer`, `string`, and `datetime`.

### Architecture, storage, and performance

- **Candidate-set materialization before `LIMIT`**: text queries resolve
  candidate document IDs and finish BM25 scoring, phrase checks, sorting, and
  highlighting in Ruby, so latency grows with the candidate set rather than
  stopping early at `LIMIT`.
- **Filter-only scans**: filter-only queries load document and field-value rows
  and evaluate predicates in Ruby instead of compiling all filters into a single
  SQL query.
- **Performance ceiling vs native FTS and search servers**: this adapter targets
  small-to-medium indexes where simplicity matters more than sub-10 ms latency
  on high-frequency terms or multi-thousand-document scans; benchmarks have only
  been measured on SQLite.
- **EAV `field_values` layout**: storing filter/sort values in one EAV table
  keeps the schema portable but adds rows and does not enforce database-native
  column types or constraints.
- **Pre-existing empty collections (`[]`) need reindexing**: `multiple: true`
  fields indexed as `[]` write a `value_type: "empty"` presence marker row, so
  documents indexed before that change must be reindexed for `filter(field:
  nil)` / `reject(field: nil)` to distinguish `[]` from `nil`.
- **Zero-DF term rows are not pruned**: term rows stay in
  `active_search_ar_terms` after `document_frequency` reaches `0` to avoid
  extra delete contention and locking on hot write paths (and
  `active_search_ar_postings` grows with token occurrences and fields under
  unique key `[term_id, document_row_id, field]`).
- **Routing values are ignored; single connection per adapter**: all indexes
  share the same five tables and `index_prefix` only prefixes stored
  `index_name` values (a declared route field still acts as an ordinary
  filter). To use a separate database or custom table names, configure
  `ActiveSearchActiveRecord::Models::Base.connects_to` /
  `establish_connection` or override `table_name` on classes under
  `ActiveSearchActiveRecord::Models`.
- **`has_search` callbacks run after commit**: model indexing runs in
  `after_commit` rather than inside the model's transaction so uncommitted
  changes are never indexed; direct adapter writes participate in the caller's
  Active Record transaction.
- **Alpha contract**: both `rails-active_search` (`0.1.0`, commit `1fb3967`) and
  this adapter are alpha software; the adapter contract and internal table
  layout may change before `1.0`.

### Database compatibility and concurrency caveats

- **Tested databases and caveats**: CI runs across Ruby `3.2`–`4.0` on SQLite,
  PostgreSQL 16, and MySQL 8, and on Ruby `4.0` on PostgreSQL 14, PostgreSQL 15,
  MariaDB 10.11, and MariaDB 11.4. Release `0.2.3` was empirically verified on
  Ruby `4.0.10` / Active Record `8.1.4.1` against PostgreSQL 14.25, PostgreSQL
  15.20, MySQL 8.0.29 (oldest arm64 `8.0.x` image), MariaDB 11.4.14, and
  MariaDB 10.11.20 (with `innodb_snapshot_isolation=OFF`, the default on
  10.11/11.4). Untested: MySQL 5.7, MySQL 8.0.0–8.0.28, PostgreSQL ≤ 13,
  MariaDB ≤ 10.10 and 11.6+, and multi-process deployments.
- **MariaDB `innodb_snapshot_isolation=ON` outer-transaction error 1020**:
  when `innodb_snapshot_isolation=ON` (opt-in on MariaDB 10.11/11.4, default in
  11.6+), concurrent writes inside a caller's outer transaction that already
  holds a read snapshot abort the entire transaction with MariaDB error 1020
  (`ER_CHECKREAD`: `Record has changed since last read`), destroying Rails'
  savepoint. Active Record raises this as `ActiveRecord::StatementInvalid`
  rather than `ActiveRecord::Deadlocked`, so `with_write_retry` cannot retry
  it. This is in the same family as the PostgreSQL outer-transaction deadlock
  caveat below; top-level writes (the normal `after_commit` / direct
  `adapter.add` path) are unaffected. MariaDB 11.6+ itself is not tested.
- **MySQL `REPEATABLE-READ` stale delta caveat**: `term_ids_for` re-reads
  missing terms with a locking read and `document_frequency` updates use
  incremental SQL deltas sorted by `term_id`, but calling the adapter inside an
  outer transaction with an existing snapshot can still observe stale posting
  rows when computing old-term deltas for a document modified elsewhere before
  the lock.
- **PostgreSQL outer-transaction deadlock**: a real `PG::TRDeadlockDetected`
  inside a caller's outer transaction aborts the whole transaction block rather
  than just the adapter's savepoint, so the retry cannot recover it; retries
  recover cleanly at top-level transactions (the normal `after_commit` / direct
  `adapter.add` path).
- **MySQL column and collation limits**: `active_search_ar_terms.term` is
  `VARCHAR(255)` (InnoDB unique-index limit under `utf8mb4`), so very long
  tokens fail in strict mode; `fields_json`, `field_lengths_json`, and
  `positions_json` use `MEDIUMTEXT` (~16 MB) on fresh installs and after
  running `active_search_active_record:upgrade` (wider payloads require
  `LONGTEXT`). Fresh installs set `collation: "utf8mb4_bin"` on both
  `active_search_ar_documents.document_id` and `active_search_ar_terms.term`
  and `limit: 53` (`DOUBLE`) on `active_search_ar_field_values.float_value`;
  older installs using `utf8mb4_0900_ai_ci` or 32-bit `float(24)` should run
  `bin/rails generate active_search_active_record:upgrade` and migrate (reindex
  if collisions occurred). The generated
  `UseUtf8mb4BinCollationForActiveSearchArTerms` and
  `UpgradeActiveSearchActiveRecordMysqlFloatAndDocumentId` migrations are
  idempotent, irreversible on `down`, and no-ops on SQLite/PostgreSQL.
- **SQLite write contention and timeouts**: configure a connection `timeout`
  (Rails defaults to 5000 ms) for concurrent writers. Separate from
  `MAX_WRITE_RETRIES` (3) for `RecordNotUnique`/`Deadlocked`, the adapter
  retries `ActiveRecord::StatementTimeout` wrapping `SQLite3::BusyException`
  within a 2.0 s monotonic time budget (`10 ms` initial backoff, doubling up to
  `250 ms`), then raises `ActiveSearch::AdapterError` wrapping the timeout;
  generic `ActiveRecord::StatementTimeout` errors are not retried.
- **Error wrapping and missing tables**: database errors matching
  `CLIENT_ERRORS` (`ActiveRecord::StatementInvalid` and
  `ActiveRecord::ConnectionNotEstablished`) are wrapped in
  `ActiveSearch::AdapterError` (original exception on `cause`), and
  `inspect_schema` returns `state: :missing` when the adapter's tables have not
  been migrated yet.

## Development

See [CONTRIBUTING.md](CONTRIBUTING.md) for bug-report guidelines, PR
requirements, and test setup.

Run the test suite with:

```sh
# SQLite (default)
bundle exec rake test

# PostgreSQL
ASAR_TEST_DB=postgresql DATABASE_URL="postgresql://user:pass@127.0.0.1:5432/asar_test" bundle exec rake test

# MySQL
ASAR_TEST_DB=mysql2 DATABASE_URL="mysql2://user:pass@127.0.0.1:3306/asar_test" bundle exec rake test
```

## License

MIT. See `LICENSE`.
