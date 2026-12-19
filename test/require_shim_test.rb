require "test_helper"
require "open3"

class RequireShimTest < ActiveSupport::TestCase
  LIB_DIR = File.expand_path("../lib", __dir__)

  [ "active_search-active_record", "active_search/active_record" ].each do |require_path|
    test "require #{require_path.inspect} registers the active_record adapter" do
      script = <<~RUBY
        require "rails"
        require #{require_path.inspect}

        unless ActiveSearch.configuration.registered_adapter_names.include?(:active_record)
          warn "expected :active_record in \#{ActiveSearch.configuration.registered_adapter_names.inspect}"
          exit 1
        end

        adapter_class = ActiveSearch.configuration.adapter_class_for(:active_record)
        unless adapter_class == ActiveSearchActiveRecord::Adapter
          warn "expected ActiveSearchActiveRecord::Adapter, got \#{adapter_class.inspect}"
          exit 1
        end

        puts "ok"
      RUBY

      output, status = Open3.capture2e(
        RbConfig.ruby, "-rbundler/setup", "-I#{LIB_DIR}", "-e", script
      )

      assert status.success?, "Subprocess failed for require #{require_path.inspect}:\n#{output}"
      assert_equal "ok\n", output
    end
  end
end
