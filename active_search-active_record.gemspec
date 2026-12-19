require_relative "lib/active_search_active_record/version"

Gem::Specification.new do |spec|
  spec.name        = "active_search-active_record"
  spec.version     = ActiveSearchActiveRecord::VERSION
  spec.authors     = [ "Prototype contributors" ]
  spec.email       = [ "prototype@example.invalid" ]
  spec.summary     = "Active Search adapter backed by ordinary Active Record tables"
  spec.description = "A database-agnostic Active Search adapter using postings, terms, and EAV tables."
  spec.homepage    = "https://example.invalid/active-search-active-record"
  spec.license     = "MIT"

  spec.required_ruby_version = ">= 3.2"
  spec.add_dependency "activerecord", ">= 8.1"
  spec.add_dependency "rails-active_search", ">= 0.1.0"

  spec.files = Dir.chdir(File.expand_path(__dir__)) do
    Dir["{lib,test,bench}/**/*", "LICENSE", "README.md", "NOTES.md", "Rakefile"]
  end

  spec.extra_rdoc_files = [ "README.md" ]
end
