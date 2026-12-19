# Continuation: finish the Active Search AR adapter prototype

Read `BRIEF.md` first; it remains the specification. Then read `NOTES.md` and
inspect the existing implementation and tests in this directory. Do not
rewrite working code wholesale.

## Where the previous session stopped

The previous Hermes session exhausted its 120-iteration budget after about
78 minutes. Its own summary says:

- Gem skeleton, Railtie/registration, schema + migration template, install
  generator, internal models, tokenizer, and a first adapter implementation
  exist.
- The test suite reached 26 tests, 53 passing assertions, 1 failure: the
  highlighting test expected a Japanese content field to be highlighted by an
  English-only query. The implementation correctly omits unmatched highlight
  fields; fix the test to query `検索` separately for that assertion (after
  verifying that reading of the code is right).
- Not done: remaining test coverage, dummy Rails app + `has_search`
  integration, registration through `config/search.yml`, generator execution
  test, ranking/BM25 length tests, batch/remove-by-filter coverage,
  benchmark, README, git commits, final NOTES.md, final full-suite run.

Verify this summary against the actual files before trusting it.

## Finish line (unchanged from BRIEF.md)

1. Fix the failing test; run the suite.
2. Complete the test coverage listed in BRIEF.md §Tests, including the dummy
   Rails app, `has_search` save/update/destroy integration, search.yml
   registration, and generator execution.
3. Add `bench/benchmark.rb` (10,000 deterministic documents) and record one
   real run's numbers in NOTES.md and README.
4. Write README.md matching implemented behaviour, with honest limitations.
5. Git: the repo is already initialized on branch `prototype`. Commit per
   logical step from here; the pre-existing uncommitted prototype may land as
   one initial commit once its tests pass, with a message saying so. Append
   progress to NOTES.md as you go.
6. Final verification: full test suite green; record the exact command and
   result in NOTES.md.

## Working rules

- Ruby 4.0.10 via rbenv:
  `export PATH="$HOME/.rbenv/bin:$HOME/.rbenv/shims:$HOME/.local/bin:$PATH"`.
- Upstream reference: `../rails-active_search-ref` at `1fb3967`.
- No upstream posting, no GitHub repository, no gem publication.
- Every README claim needs a test or recorded benchmark output behind it.
- Final message: summary, test command + result, benchmark headline numbers,
  three most important limitations.
