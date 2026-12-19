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
- The corpus generator is synthetic. Its vocabulary and distribution are more realistic than the original benchmark, but it does not model a production corpus or natural-language frequency tables.
- The implementation has only been exercised on SQLite. Portability across PostgreSQL and MySQL is a design goal, not a tested claim.
- Concurrent same-document replacement has not been tested with multiple database connections.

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
