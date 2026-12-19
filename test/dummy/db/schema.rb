ActiveRecord::Schema.define do
  create_table :articles, if_not_exists: true do |t|
    t.string :title
    t.text :content
    t.integer :account_id
    t.timestamps
  end
end
