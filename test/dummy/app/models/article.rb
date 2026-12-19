class Article < ApplicationRecord
  has_search index: :articles, async: false
end
