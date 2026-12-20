require_relative "test_helper"
require_relative "../../package/luci-app-openclash-rules-studio/root/usr/libexec/openclash-rules-studio/lib/openclash_rules_studio"

class CoreContractTest < Minitest::Test
  def test_unknown_command_returns_structured_error
    stdout, _stderr, status = run_core("unknown", {})
    payload = JSON.parse(stdout)

    assert_equal 0, status.exitstatus
    assert_equal false, payload["ok"]
    assert_equal "unknown_command", payload.dig("error", "code")
  end

  def test_invalid_json_request_file_is_unlinked
    Dir.mktmpdir do |tmpdir|
      input_path = File.join(tmpdir, "request.json")
      File.write(input_path, "{not json")
      stdout, _stderr, status = Open3.capture3(
        RbConfig.ruby, TestPaths::CORE, "state", input_path
      )

      assert_equal 0, status.exitstatus
      assert_equal "invalid_json", JSON.parse(stdout).dig("error", "code")
      refute File.exist?(input_path), "request file must not survive a parse failure"
    end
  end

  # B14: SystemStackError / NoMemoryError are not StandardErrors;
  # dispatch must still return a structured JSON error instead of
  # dying with no output.
  def test_dispatch_returns_structured_error_for_non_standard_errors
    [SystemStackError, NoMemoryError].each do |error_class|
      application = OpenclashRulesStudio::Application
      application.define_singleton_method(:new) { raise error_class }
      begin
        result = OpenclashRulesStudio.dispatch("ping", {})
      ensure
        application.singleton_class.send(:remove_method, :new)
      end

      assert_equal false, result["ok"]
      assert_equal "core_failed", result.dig("error", "code")
      assert_equal error_class.name, result.dig("error", "message")
      # The result must survive the core's JSON.generate.
      assert_equal result, JSON.parse(JSON.generate(result))
    end
  end
end
