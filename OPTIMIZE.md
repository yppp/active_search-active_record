# Optimization + close-out: Active Search AR adapter prototype

Read `BRIEF.md` for the specification. The prototype is functionally
complete: `bundle exec rake test` passes with 46 runs / 108 assertions
(verified independently). README.md exists but its benchmark section is a
placeholder. NOTES.md was never updated and nothing is committed yet.

## Measured problem (2026-12-18, Oracle box, SQLite)

A 10,000-document benchmark run (`bench/benchmark.rb`, seed 20260718) showed
unacceptable performance:

- Indexing took roughly 5 minutes for 10,000 short documents
  (~33 docs/sec; approximate, from file timestamps — measure precisely).
- The query phase (5 query types × 50 runs + warmups) did not finish in
  16 minutes; the run was killed at 21 minutes total. Average query latency
  is therefore worse than ~3.7 s.
- Resulting database: 31,420,416 bytes; 10,000 documents; 54 terms;
  339,894 postings; 40,000 field values.
- The benchmark corpus is also unrealistic: 18 English + 13 Japanese words,
  so top terms match 59–82% of all documents (`検索` df 6,825/10,000,
  `ruby`-class terms ~5,900/10,000). Real corpora have far lower document
  frequencies for most terms. Both the code and the benchmark need work;
  do not use a friendlier corpus to hide a slow code path — report both.

## Tasks, in order

1. Profile the write path and the query path at 1,000 documents first.
   Record where time goes in NOTES.md (queries per document, AR object
   instantiation, JSON parsing, per-term lookups, etc.).
2. Optimize the write path. Likely suspects to verify, not assume:
   `find_or_create_by!` per term per document, one INSERT per posting /
   field value, repeated term-frequency updates. Use bulk operations
   (`insert_all` / `upsert_all`), an in-batch term cache, and aggregated
   document-frequency deltas. Preserve transactional semantics and every
   existing test.
3. Optimize the query path. Likely suspects: loading full AR objects for
   postings/documents/field values, loading field values for text-only
   queries, scoring every candidate in Ruby with JSON parsing per document.
   Use `pluck`/raw rows, load only what the query needs, and push
   aggregation into SQL where portable. Preserve exact result semantics
   (scores may change only if a test documents why).
4. Make the benchmark realistic and observable:
   - Vocabulary of at least ~2,000 English and ~1,000 Japanese terms with a
     skewed (Zipf-like) distribution; document lengths similar to now.
   - Print progress with flushing (indexing done + seconds, each query type
     done) so a long run is never a black box.
   - Default QUERY_RUNS 20.
   - Keep the old high-frequency-term case as an explicitly labelled
     worst-case query if cheap to include.
5. Run the full benchmark at 10,000 documents and record real numbers.
   Targets to aim for (report honestly if missed): indexing ≥ 500 docs/sec;
   term-query p50 < 100 ms on the realistic corpus.
6. Finish close-out: README benchmark section with the real numbers,
   NOTES.md with profile findings + final results + known gaps, transient
   cleanup, git commits in logical steps on branch `prototype`, clean tree.

## Rules

- Ruby 4.0.10 via rbenv:
  `export PATH="$HOME/.rbenv/bin:$HOME/.rbenv/shims:$HOME/.local/bin:$PATH"`.
- Full test suite must stay green; record the exact command and result.
- No upstream posting, no GitHub repository, no gem publication.
- Commit per logical step; append progress to NOTES.md as you go.
- Final message: profile findings, before/after numbers, test result,
  commit list, three most important remaining limitations.
