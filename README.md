# Active Search Active Record adapter

`active_search-active_record` is an **alpha** adapter (`0.2.1`) for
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
`collation: "utf8mb4_bin"` on `active_search_ar_terms.term` (so kana and
accented variants such as `か`/`が` and `café`/`cafe` do not collide in the
unique term index) and `limit: 16_777_215` (`MEDIUMTEXT`) on `fields_json`,
`field_lengths_json`, and `positions_json`.

### Upgrading from 0.1.0

Update your `Gemfile` to `gem "active_search-active_record", "~> 0.2.0"`, run
`bundle update active_search-active_record`, then generate and run the upgrade
migrations:

```sh
bin/rails generate active_search_active_record:upgrade
bin/rails db:migrate
```

The upgrade generator emits two idempotent migrations:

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

The default operator is AND across whitespace-separated clauses. Within a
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

## Limitations

- Candidate text queries use postings, but BM25 scoring and phrase/highlight
  processing finish in Ruby. Latency grows with the candidate set; a term
  matching nearly every document is slow.
- Filter-only queries scan document and field-value rows rather than compiling
  all predicates into one SQL query.
- Filterable values use an entity-attribute-value table. It is flexible but
  adds rows and does not preserve database-native constraints or column types.
- There is no stemming, synonym expansion, typo tolerance, fuzzy matching,
  aggregation, grouping, autocomplete, or advanced highlighting analysis.
- **Non-Latin, non-CJK scripts** (such as Cyrillic, Greek, Arabic, Hebrew,
  Devanagari, and Thai) are tokenized as whole word runs without dictionary
  segmentation or script-specific stemming/diacritic folding (so unspaced
  scripts such as Thai match space-delimited runs rather than sub-words).
- **Pre-existing empty collections (`[]`)**: `multiple: true` fields indexed
  as `[]` now write a `value_type: "empty"` presence marker row in
  `active_search_ar_field_values` (no migration needed). Documents indexed
  before this change with `[]` values must be reindexed for
  `filter(field: nil)` / `reject(field: nil)` to distinguish them from `nil`.
- **MySQL column limits:** `active_search_ar_terms.term` is `VARCHAR(255)` (to
  stay within InnoDB unique index key limits under `utf8mb4`), so very long
  tokens (such as long URLs or hashes) will fail on MySQL strict mode. On
  MySQL, fresh installs and `active_search_active_record:upgrade` define
  `fields_json`, `field_lengths_json`, and `positions_json` as `MEDIUMTEXT`
  (`limit: 16_777_215`, ~16 MB); payloads exceeding 16 MB require widening
  further to `LONGTEXT` in your migration. Existing 0.1.0 MySQL installs that
  still have `TEXT` (65,535 bytes) should run
  `bin/rails generate active_search_active_record:upgrade` and migrate.
- Routing values are accepted but ignored. All indexes share the same tables;
  a declared route field still acts as an ordinary filter.
- The adapter uses `ActiveSearchActiveRecord::Models::Base` for all queries,
  transactions, schema checks, and SQL quoting. By default it shares the
  application's primary Active Record connection. To point the search tables at
  a separate database connection, configure `Models::Base.connects_to` (or
  `Models::Base.establish_connection`) in an initializer; you can also override
  `table_name` on the classes under `ActiveSearchActiveRecord::Models` if you
  need custom table names or prefixes. Routing values remain accepted but
  ignored, and a single adapter instance does not manage multiple connections.
- `index_prefix` is supplied by Active Search's base adapter and is included
  in the stored index name. The prefix does not create a separate database,
  table, or connection.
- The postings table grows with token occurrences and fields. Its unique key
  is `[term_id, document_row_id, field]`, and term rows remain after their
  document frequency reaches zero.
- The test suite and multi-connection same-document concurrency tests have been
  verified on SQLite, PostgreSQL 16.16, and MySQL 8.0.46. MariaDB, older
  PostgreSQL/MySQL versions, and multi-process deployments have not been tested,
  and performance benchmarks have only been measured on SQLite.
- **MySQL collation note:** Fresh installs automatically set
  `collation: "utf8mb4_bin"` on `active_search_ar_terms.term`. If your table was
  created with a case/accent-insensitive collation (such as
  `utf8mb4_0900_ai_ci`), run `bin/rails generate
  active_search_active_record:upgrade` and migrate. The generated
  `UseUtf8mb4BinCollationForActiveSearchArTerms` migration is idempotent,
  irreversible on `down`, and a no-op on SQLite/PostgreSQL (the companion
  `UpgradeActiveSearchActiveRecordSchema` migration runs on all three
  databases).
- On MySQL under `REPEATABLE-READ`, `term_ids_for` re-reads missing terms with
  a locking read so concurrent term inserts resolve without `KeyError`, and
  `document_frequency` updates use incremental atomic SQL deltas
  (`document_frequency + delta` / `- delta`) sorted by `term_id`. Calling the
  adapter inside an outer transaction that already established a snapshot can
  still observe stale posting rows when computing old-term deltas for a
  document modified elsewhere before the lock.
- Database errors matching `CLIENT_ERRORS` (`ActiveRecord::StatementInvalid`
  and `ActiveRecord::ConnectionNotEstablished`) are wrapped in
  `ActiveSearch::AdapterError` (with the original exception on `cause`), and
  `inspect_schema` returns `state: :missing` when the adapter's tables have not
  been migrated yet.
- On SQLite, configure a connection `timeout` (Rails defaults to 5000 ms) for
  concurrent writers. Separate from the `MAX_WRITE_RETRIES` (3) retry limit for
  `RecordNotUnique`/`Deadlocked`, the adapter retries
  `ActiveRecord::StatementTimeout` wrapping `SQLite3::BusyException` within a
  bounded 2.0 s total monotonic time budget (`10 ms` initial backoff, doubling
  up to `250 ms`). Once the budget is exhausted (including when a single wait
  exceeds 2.0 s because the connection `timeout` is longer than the budget),
  the write raises `ActiveSearch::AdapterError` wrapping
  `ActiveRecord::StatementTimeout` (whose `cause` is `SQLite3::BusyException`).
  Generic `ActiveRecord::StatementTimeout` errors are not retried.
- On PostgreSQL, a real `PG::TRDeadlockDetected` inside a caller's *outer*
  transaction aborts the entire transaction block rather than only the
  adapter's savepoint, so the adapter's retry cannot recover it. Retries
  recover cleanly at top-level transactions (the normal `after_commit` / direct
  `adapter.add` path).

## Development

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
