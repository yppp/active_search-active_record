# Active Search Active Record adapter

`active_search-active_record` is an **alpha** adapter (`0.1.0`) for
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
  index lives in four ordinary Active Record tables, so queries behave the same
  across all three databases and direct adapter writes participate in the
  caller's Active Record transaction.

> **Alpha status:** Both `rails-active_search` and this adapter are alpha
> software. This release is verified against `rails-active_search` `0.1.0`
> (commit `1fb3967`). The adapter contract and internal table layout may change
> before `1.0`.

## Installation

Add `rails-active_search` and `active_search-active_record` to your `Gemfile`:

```ruby
gem "rails-active_search", ">= 0.1.0"
gem "active_search-active_record", "~> 0.1.0"
```

Run `bundle install`, then generate and run the migration:

```sh
bin/rails generate active_search_active_record:install
bin/rails db:migrate
```

On MySQL, fresh installs created by the install generator automatically set
`collation: "utf8mb4_bin"` on `active_search_ar_terms.term` so kana and
accented variants (such as `か`/`が` and `café`/`cafe`) do not collide in the
unique term index.

### Upgrading existing MySQL installs

If `active_search_ar_terms` was created before the `utf8mb4_bin` collation fix
(for example with MySQL 8.0's default `utf8mb4_0900_ai_ci`), generate and run
the upgrade migration:

```sh
bin/rails generate active_search_active_record:upgrade
bin/rails db:migrate
```

The upgrade migration is idempotent and is a no-op on SQLite and PostgreSQL.
On MySQL it alters `active_search_ar_terms.term` to `utf8mb4_bin` (preserving
the column length) and raises `ActiveRecord::IrreversibleMigration` on `down`
because the prior collation is unknown and distinct terms may collide if
reverted. Reindex if any documents previously failed to index or collided
under the old collation.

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

The adapter registers itself when required in a Rails application (via its
Railtie). In a non-Rails process, call `ActiveSearchActiveRecord.register!`
before building a store.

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

The install generator creates four ordinary tables:

- `active_search_ar_documents` stores the external document id, serialized hit
  fields, and per-field lengths.
- `active_search_ar_terms` stores terms and document frequency.
- `active_search_ar_postings` stores term, field, frequency, and positions.
- `active_search_ar_field_values` stores typed filter and sort values in an
  entity-attribute-value layout.

Text is normalized with Unicode NFKC and downcased. Latin/digit runs become
word tokens; `.`, `_`, and `-` remain inside a run only when they occur between
alphanumerics. Hiragana, Katakana, Han, and Hangul runs emit character
unigrams and bigrams. A one-character CJK query uses its unigram; a longer CJK
query requires all of its bigrams. Field length counts Latin words plus CJK
characters, not emitted bigrams.

Text queries find candidates through the postings table and compute BM25
relevance in Ruby, including per-field length normalization and optional
`field_weights`. Scores are ordered from highest to lowest; ties use the
document row id. Filter-only queries scan the index's documents and inspect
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
Article.search("prog*")                      # Latin prefix
Article.search("検索")                         # Japanese bigram
Article.search("検")                           # Japanese single-character query
```

Text search can be restricted to declared text fields:

```ruby
Article.search("ruby", fields: [ :title ])
```

Filtering and sorting support scalar values, arrays, ranges, missing values,
rejected conditions, and `filter_any` groups. Multiple-value fields match when
any element matches, including for range filters.

Highlighting supports the default HTML markers, custom per-field markers, and
word- or character-based snippets. A field with no matching text has no
highlight entry.

## Benchmark and performance ceiling

One measured run used Ruby 4.0.10, Rails 8.1.4.1, and SQLite 3.54.1 with a
deterministic seed of `20260718`. The script indexed 10,000 mixed
Japanese/English documents and ran 20 timed searches of each query type after a
warmup.

Command:

```sh
DOCUMENT_COUNT=10000 QUERY_RUNS=20 bundle exec ruby bench/benchmark.rb
```

The corpus uses 2,000 English and 1,000 Japanese terms with a Zipf-like
distribution and document lengths comparable to the original benchmark. The
script prints flushed progress while indexing and after every query.

| Measurement | Result |
| --- | ---: |
| Indexing | 36.512 s |
| Indexing rate | 273.9 docs/sec |
| Documents | 10,000 |
| Terms | 3,010 |
| Postings | 416,115 |
| Field values | 40,000 |
| SQLite file size | 39,170,048 bytes |

Query latency in milliseconds:

| Query | p50 | p95 |
| --- | ---: | ---: |
| Japanese compound term | 611.143 | 657.419 |
| English term | 23.777 | 29.346 |
| Phrase | 976.877 | 1,035.088 |
| Text + filter | 22.696 | 23.622 |
| Filter only | 224.550 | 275.211 |
| Worst case (legacy high-frequency `検索`) | 133.156 | 141.099 |

The original target of at least 500 docs/sec was missed. The 100 ms term-query
target was met for the selected English term but missed for the selected
Japanese compound term (p50 `611.143 ms`): that compound term is emitted as
multiple bigrams and matched 9,959 of 10,000 documents, so it exercises a large
candidate set. The legacy high-frequency case is retained and labelled rather
than removed. These are measurements on SQLite, not a comparison with a native
full-text engine.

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
- Routing values are accepted but ignored. All indexes share the same tables;
  a declared route field still acts as an ordinary filter.
- The adapter uses the application's single Active Record connection. It does
  not provide a separate search-database connection or a separate transaction.
- `index_prefix` is supplied by Active Search's base adapter and is included
  in the stored index name. The prefix does not create a separate database,
  table, or connection.
- The postings table grows with token occurrences and fields. Its unique key
  is `[term_id, document_row_id, field]`, and term rows remain after their
  document frequency reaches zero.
- The test suite and multi-connection same-document concurrency tests have been
  verified on SQLite, PostgreSQL 16.16, and MySQL 8.0.46. On MySQL, fresh
  installs automatically apply `utf8mb4_bin` to `active_search_ar_terms.term`;
  existing MySQL installs must run `active_search_active_record:upgrade` (see
  above). MariaDB, older PostgreSQL/MySQL versions, and multi-process
  deployments have not been tested, and performance benchmarks have only been
  measured on SQLite.
- On SQLite, configure a connection `timeout` (Rails defaults to 5000 ms) for
  concurrent writers. Separate from the `MAX_WRITE_RETRIES` (3) retry limit for
  `RecordNotUnique`/`Deadlocked`, the adapter retries
  `ActiveRecord::StatementTimeout` wrapping `SQLite3::BusyException` within a
  bounded 2.0 s total monotonic time budget (`10 ms` initial backoff, doubling
  up to `250 ms`). Once the budget is exhausted (including when a single wait
  exceeds 2.0 s because the connection `timeout` is longer than the budget),
  the write raises `ActiveRecord::StatementTimeout` wrapping
  `SQLite3::BusyException`. Generic `ActiveRecord::StatementTimeout` errors
  are not retried.
- On MySQL under `REPEATABLE-READ`, `term_ids_for` re-reads missing terms with
  a locking read so concurrent term inserts resolve without `KeyError`, but
  `recompute_all_frequencies` uses a plain `SELECT DISTINCT`. Calling the
  adapter inside an outer transaction that already established a snapshot (for
  example, by running an earlier query) can write a stale `document_frequency`;
  other writers running from stale snapshots can preserve or reintroduce the
  stale value. Recovery requires a later write executing from a fresh snapshot
  after the concurrent writes have committed.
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
