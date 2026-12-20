# Contributing

Thanks for helping improve `active_search-active_record`. This gem is an alpha
adapter with a deliberately small scope, so please check the
[Non-goals and unsupported behavior](README.md#non-goals-and-unsupported-behavior)
section before opening an issue or pull request.

## Bug reports

A bug report should show a deviation from documented behavior — for example,
wrong search results, broken highlighting, a schema or migration failure, or a
crash on a supported database.

Do not report items listed in
[Non-goals and unsupported behavior](README.md#non-goals-and-unsupported-behavior)
as bugs. If you want to change one of those limits, open a feature proposal or
pull request instead.

Include in your report:

- Ruby, Rails/Active Record, `rails-active_search`, and database versions.
- A minimal reproduction (test case or script) showing expected vs. actual
  behavior.
- Whether the issue occurs on SQLite, PostgreSQL, MySQL, or all three.

## Pull requests

### Bug fixes

Keep bug-fix PRs focused on a single documented defect and include a regression
test that fails before the fix and passes after it.

### New capabilities

Do not submit partial patches for new search capabilities (for example, changing
only the tokenizer without updating queries, highlighting, tests, or docs). A
feature PR that adds a new capability should cover the full stack:

1. **Tokenizer** (`lib/active_search_active_record/tokenizer.rb`) if indexing
   or term splitting changes.
2. **Query parsing and execution**
   (`lib/active_search_active_record/query_parser.rb`,
   `lib/active_search_active_record/adapter/query_building.rb`, and
   `adapter/scoring.rb` as needed).
3. **Highlighting** (`lib/active_search_active_record/adapter/highlighting.rb`)
   so offsets, markers, and snippets stay aligned with indexed positions.
4. **Tests across SQLite, PostgreSQL, and MySQL** (matching the CI matrix in
   `.github/workflows/ci.yml`).
5. **Documentation** updates in `README.md` (including updating the non-goals
   section if a limit is lifted) and `CHANGELOG.md`.

### AI-assisted contributions

AI-assisted issues and pull requests are welcome, provided you:

- Disclose the AI assistance in the issue or PR description.
- Review the code and claims yourself against the repository.
- Include a working reproduction and tests demonstrating the fix or feature.

## Running the test suite

Install dependencies:

```sh
bundle install
```

Run tests against each supported database:

```sh
# SQLite (default, in-memory)
bundle exec rake test

# PostgreSQL
ASAR_TEST_DB=postgresql DATABASE_URL="postgresql://user:pass@127.0.0.1:5432/asar_test" bundle exec rake test

# MySQL
ASAR_TEST_DB=mysql2 DATABASE_URL="mysql2://user:pass@127.0.0.1:3306/asar_test" bundle exec rake test
```

`ASAR_TEST_DATABASE_URL` is also accepted as an alias for `DATABASE_URL`. The
PostgreSQL and MySQL URLs must point to an existing, writable test database;
the suite recreates the `active_search_ar_*` tables on startup.

CI runs this suite across Ruby `3.2`, `3.3`, `3.4`, and `4.0` on SQLite,
PostgreSQL 16, and MySQL 8.

## Development notes

- Check `git diff` and keep changes scoped to the task.
- Do not modify `LICENSE` or bump the gem version unless asked.
