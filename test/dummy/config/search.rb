ActiveSearch.define_index(:articles) do
  text :title
  text :content
  integer :account_id
end
