require_relative "lib/active_search_active_record/version"

Gem::Specification.new do |spec|
  spec.name        = "active_search-active_record"
  spec.version     = ActiveSearchActiveRecord::VERSION
  spec.authors     = [ "yppp" ]
  spec.email       = [ "yppp@users.noreply.github.com" ]
  spec.summary     = "Active Search adapter using ordinary Active Record tables, CJK bigrams, and BM25 (alpha)"
  spec.description = "Alpha adapter for rails-active_search that stores the inverted index in ordinary Active Record tables without requiring an external search engine or database-native full-text features (FTS5, tsvector, FULLTEXT). Supports Unicode NFKC normalization, CJK unigram/bigram tokenization, BM25 scoring, filtering, sorting, pagination, and highlighting across SQLite, PostgreSQL, and MySQL."
  spec.homepage    = "https://github.com/yppp/active_search-active_record"
  spec.license     = "MIT"

  spec.metadata["homepage_uri"]    = spec.homepage
  spec.metadata["source_code_uri"] = spec.homepage
  spec.metadata["changelog_uri"]   = "#{spec.homepage}/blob/main/CHANGELOG.md"
  spec.metadata["bug_tracker_uri"] = "#{spec.homepage}/issues"
  spec.metadata["rubygems_mfa_required"] = "true"

  spec.required_ruby_version = ">= 3.2"
  spec.add_dependency "activerecord", ">= 8.1"
  spec.add_dependency "rails-active_search", ">= 0.1.0", "< 1.0"

  spec.files = Dir.chdir(File.expand_path(__dir__)) do
    Dir["lib/**/*", "LICENSE", "README.md", "CHANGELOG.md"].select { |path| File.file?(path) }
  end

  spec.extra_rdoc_files = [ "README.md", "CHANGELOG.md" ]
end
