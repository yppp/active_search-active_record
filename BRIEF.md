# Prototype brief: Active Search adapter backed only by Active Record tables

## Goal

Build a working prototype gem, `active_search-active_record`, that plugs into
37signals' alpha `rails-active_search` as a custom store adapter named
`:active_record`.

The differentiator is narrow and explicit:

- The inverted index lives in ordinary Active Record tables.
- No Elasticsearch/OpenSearch/etc.
- No database-native full-text feature (no SQLite FTS5, no PostgreSQL
  tsvector/GIN, no MySQL FULLTEXT).
- The same behaviour is intended to work on any Active Record database.
- Japanese/CJK text is searchable out of the box through character bigrams.
- Index writes participate in the caller's database transaction when the
  adapter is called inside one. (Active Search's own model callbacks still run
  after commit; do not claim model saves and indexing are one transaction
  unless a test actually proves that path.)

This is a prototype for evaluation and a possible upstream proposal. Do not
post anything upstream, do not create a GitHub repository, and do not publish
a gem.

## Reference

- Upstream reference checkout: `~/rails-active_search-ref`
- Pinned commit: `1fb3967` (`Merge pull request #3 ...`)
- Read at least:
  - `docs/custom_adapters.md`
  - `lib/active_search/store_adapters/base.rb`
  - `lib/active_search/store_adapters/index_lifecycle.rb`
  - `lib/active_search/capabilities.rb`
  - `lib/active_search/document.rb`
  - `lib/active_search/query_context.rb`
  - `lib/active_search/conditions.rb`
  - `lib/active_search/index/definition.rb`
  - `lib/active_search/index/field.rb`
  - `lib/active_search/highlighting.rb` and its options classes
  - relevant parts of `test/store_adapters/adapter_test.rb`,
    `test/store_adapters/highlighting_test.rb`, and
    `test/transaction_indexing_test.rb`

The adapter contract is alpha and may move. Code against the pinned checkout,
not against memory of Searchkick/pg_search APIs.

## Working rules

- Work in `~/active-search-active-record` on the Oracle box.
- Initialize git there if needed. Use branch `prototype`.
- Commit per logical step on that branch. Append progress to `NOTES.md` as you
  go, not only at the end, so a dead session is self-describing from
  `git log` + `NOTES.md`.
- Ruby is 4.0.10 via rbenv; Rails/Active Record 8.1.4.1 is installed.
  Use `export PATH="$HOME/.rbenv/bin:$HOME/.rbenv/shims:$HOME/.local/bin:$PATH"`.
- The Gemfile should depend on the reference checkout by path for the
  prototype (`gem "rails-active_search", path: "../rails-active_search-ref"`),
  plus `sqlite3` for tests. The gemspec should declare a normal dependency on
  `rails-active_search` and `activerecord` (not the path).
- Prefer small, readable Ruby in Rails style. No clever metaprogramming where
  a plain class works.
- Every behaviour claimed in README must be covered by a test or a benchmark
  script output recorded in `NOTES.md`.

## Required shape

### Gem skeleton

- `active_search-active_record.gemspec`, `Gemfile`, `Rakefile`, `README.md`,
  `LICENSE` (MIT), `lib/active_search-active_record.rb`,
  `lib/active_search_active_record.rb`, version file.
- Namespace: `ActiveSearchActiveRecord`.
- Adapter class: `ActiveSearchActiveRecord::Adapter`, inheriting from
  `ActiveSearch::StoreAdapters::Base`.
- A Railtie (loaded only when Rails is present) that registers the adapter:
  `ActiveSearch.register_adapter :active_record, "ActiveSearchActiveRecord::Adapter"`.
- Also provide `ActiveSearchActiveRecord.register!` for non-Rails/test use.
- Install generator: `rails generate active_search_active_record:install`
  writing a migration that creates the tables below. If a full generator test
  is too heavy, at minimum test the migration template by rendering/running
  the same schema definition the generator emits. Prefer a real generator
  test if feasible in the dummy app.

### Schema (ordinary tables only)

Prefix tables with `active_search_ar_`:

1. `active_search_ar_documents`
   - `index_name` string, not null
   - `document_id` string, not null
   - `fields_json` text (the stored document fields, for hit fields and
     highlighting; dates/datetimes serialized losslessly enough to round-trip
     to the microsecond)
   - `field_lengths_json` text (token-unit length per text field, for BM25)
   - timestamps
   - unique index on `[index_name, document_id]`

2. `active_search_ar_terms`
   - `index_name` string, not null
   - `term` string, not null
   - `document_frequency` integer, not null, default 0
   - unique index on `[index_name, term]`

3. `active_search_ar_postings`
   - `term_id` bigint, not null
   - `document_id` bigint, not null (FK to documents table row id; name the
     column clearly, e.g. `document_row_id`, to avoid confusion with the
     external document id string)
   - `field` string, not null
   - `term_frequency` integer, not null
   - `positions_json` text (array of integer positions)
   - unique index on `[term_id, document_row_id, field]`
   - index on `document_row_id`

4. `active_search_ar_field_values` (for filters and sorting)
   - `document_row_id` bigint, not null
   - `field` string, not null
   - `value_type` string, not null
   - typed value columns: `string_value`, `integer_value` (bigint),
     `float_value`, `boolean_value`, `date_value`, `datetime_value`
   - one row per scalar value; `multiple: true` fields get one row per element
   - indexes that make field+value lookups reasonable, e.g.
     `[field, string_value, document_row_id]`,
     `[field, integer_value, document_row_id]`, and equivalents where cheap.
     Do not create an absurd number of indexes; note the trade-off.

Internal Active Record models for these tables, namespaced under
`ActiveSearchActiveRecord::Models` or similar, with explicit `table_name`.
They must not pollute the host app's model namespace.

### Tokenizer

`ActiveSearchActiveRecord::Tokenizer` with a small public API, e.g.
`Tokenizer.tokenize(text)` returning tokens with term and position, and a
query-side entry point if it needs to differ.

Required behaviour:

- Unicode NFKC normalization, then downcase.
- Latin/digit runs become word tokens. Keep internal `.`, `_`, `-` only when
  between alphanumerics if that is simple; otherwise split. Decide, test, and
  document.
- CJK runs (Hiragana, Katakana, Han, Hangul): index unigrams and bigrams.
  Query side: a single CJK character searches the unigram; a run of 2+
  characters searches its bigrams (so `全文検索` requires 全文・文検・検索).
- Positions must support phrase checking: consecutive tokens in the same
  field at consecutive positions.
- Field length for BM25: count Latin words + CJK characters (not emitted
  bigram count), or justify a different unit in NOTES.md.

### Adapter behaviour

Implement the Base contract: `write`, `delete`, `flush`, `build_raw_query`,
`execute_query`, `ping`, `capabilities`, plus `observe_index` (and
`perform_drop` deleting this index's rows, not dropping shared tables).

- `observe_index`: if the tables do not exist, raise
  `ActiveRecord::StatementInvalid` with a message naming the missing table /
  install generator. Otherwise report every declared field as observed with
  its role, so writes are not narrowed.
- Honour `index_prefix` (Base provides it): the stored `index_name` is
  `index.index_name`.
- Routing: accept and ignore the routing value (one shared set of tables;
  the route field filter still narrows results). Document this.
- `write`: replace any existing document with the same index+id atomically in
  a transaction: decrement old terms' document frequencies, delete old
  postings/field values, upsert the document row, insert terms (creating as
  needed), postings, and field values, increment document frequencies.
  Handle the unique-term race at least by retrying once on
  `ActiveRecord::RecordNotUnique` inside a savepoint, or document why the
  prototype does not. Absent fields must not leave stale values.
- `delete`: remove document, postings, field values; decrement frequencies.
  Deleting a missing id is a no-op.
- `flush`: apply add/remove operations in one transaction.
- `remove_by_filter`: Base's paging implementation is acceptable if it works
  through your search+delete; override only if needed.
- Capabilities: highlighting true (words and characters snippet units if you
  implement both, otherwise declare only what works), operator true,
  missing_filters true, index_creation false, collection_ranges true only if
  range filters on multiple fields actually work, max_result_window nil or a
  declared cap with a reason.

### Query behaviour

`build_raw_query` returns a plain query-plan object (Data or Struct) that a
`native` modifier block could inspect/replace; `execute_query` runs it and
returns `{ total:, results: [{ id:, score:, fields:, highlights: }] }`.

Required:

- Text search over the requested fields (default: all text fields).
- Default operator AND across query tokens; `operator: :or` supported.
- Quoted phrase: `"ruby programming"` and a quoted Japanese phrase must
  match only documents where the tokens are consecutive in one field.
- Prefix: a trailing `*` on a Latin token (`prog*`) matches terms with that
  prefix. Document that CJK does not need it.
- BM25 ranking with per-field length normalization. Field weights
  configurable via adapter options (`field_weights: { title: 3.0 }` in
  search.yml terms; note YAML keys arrive as strings/symbols—handle both).
  Default weight 1.0. `sort_by_relevance` and the default order for a text
  query are best score first; ties broken deterministically (document row id
  or external id—pick one and test it).
- Filter-only query (no text) returns matching documents, score 0.0 or nil
  per the contract other adapters follow; check what Results/Hit expect.
- Filters: equality, IN array, ranges (open/closed/exclusive), missing
  (`nil`, and `[value, nil]`), `reject` (negated conditions), `filter_any`
  groups, repeated conditions on one field, empty positive array matches
  nothing, empty negated array excludes nothing. Multiple-value fields match
  when any element matches; range on a multiple field matches when one
  element is in range (if you claim collection_ranges).
- Sorting by a filterable field asc/desc, with a deterministic tiebreak.
  Missing values sort consistently; document where they land.
- Pagination: limit/offset, exact total, zero limit still reports total.
- Hit fields: return stored fields cast back to declared types (integer,
  float, boolean, date, datetime to the microsecond, string/text, multiple
  arrays). Absent fields read back nil/absent per contract—match what
  `Results`/`Hit` do with the fields hash.
- Highlighting: wrap matches in the configured markers using
  `ActiveSearch::Highlighting.fragment` conventions (private-use sentinels,
  HTML escaping for html format). Per-field markers and snippet options
  (words/characters) as declared in capabilities. A field with no match has
  no highlight entry. Highlighting must not break on Japanese text or on
  text containing HTML.

Implementation latitude: candidate generation must go through the postings
table (not load every document for a text query). Scoring/filtering may
finish in Ruby over the candidate set for the prototype, but say so in
README/NOTES with the measured cost. Filter-only queries may scan the index's
documents through field_values; note that too.

### Tests

A minimal dummy Rails app under `test/dummy` (SQLite), or an equivalent
harness that boots enough Rails for Active Search's engine, `has_search`,
and generators. Tests must cover at least:

1. Tokenizer: English words, case folding, NFKC (e.g. full-width), Japanese
   bigrams/unigram, mixed text, positions.
2. Write + search: English match, Japanese substring match
   (document `全文検索インデックス`, query `検索`), single-kanji query,
   no-match query, field restriction.
3. Ranking: document mentioning the term more / in a weighted field ranks
   first; BM25 length effect sanity (short doc beats long doc with same tf).
4. Operator AND vs OR; quoted phrase; prefix.
5. Update replaces old terms (old query no longer matches, frequencies do
   not leak: deleting/updating does not corrupt later scores—assert term
   document_frequency values directly in one test).
6. Delete; batch flush with mixed add/remove; remove_by_filter.
7. Filters: equality, IN, range, missing, reject, filter_any, multiple
   field, empty array.
8. Sort asc/desc; pagination total/limit/offset; zero limit.
9. Hit fields round-trip types incl. datetime microsecond and multiple.
10. Highlight: English, Japanese, HTML escaping, custom markers, no-match
    field absent.
11. Transaction: adapter write inside a transaction that rolls back leaves
    no document/postings; committed write is searchable.
12. `has_search` integration: a model in the dummy app indexes on save
    (after commit), updates, and is removed on destroy; search returns the
    record with `hit.score`.
13. Registration: adapter resolvable through `config/search.yml`
    (`adapter: active_record`) in the dummy app.
14. Missing tables: observe/write raises the documented error.

Run the full suite and record the exact command and result in NOTES.md.

### Benchmark

`bench/benchmark.rb`: deterministic corpus (seeded RNG), default 10,000
documents mixing Japanese and English text plus filter fields. Report:

- indexing wall time and docs/sec (batch flush),
- row counts for documents/terms/postings/field_values,
- SQLite database file size,
- query latency p50/p95 for: Japanese term, English term, phrase,
  text+filter, filter-only.

Record one run's numbers in NOTES.md and README (labelled as prototype,
SQLite, this machine). Do not fabricate comparisons against FTS5/tsvector;
if you add a comparison, it must actually run.

### README

- What it is, status alpha/prototype, pinned Active Search commit.
- Install: Gemfile, generator, migrate, `adapter: active_record` in
  `config/search.yml`, index definition and `has_search` example.
- How it works: tables, tokenizer, BM25, transaction behaviour.
- Query syntax: AND default, OR, phrase, prefix.
- Limitations, honestly: candidate-set scoring in Ruby, EAV field values,
  no stemming/synonyms/typo tolerance, routing ignored, single database
  connection, index_prefix semantics, posting-table growth.
- Why it might belong upstream, in a few lines, without overselling.

## Done means

- `bundle exec rake test` (or the documented equivalent) passes.
- Benchmark script runs and its output is recorded.
- README matches implemented behaviour.
- `git log` shows logical commits; `NOTES.md` records decisions, test
  results, benchmark numbers, and known gaps.
- Final message: summary, test command + result, benchmark headline numbers,
  and the three most important limitations. No upstream posting.
