require_relative "test_helper"
require_relative "../../package/luci-app-openclash-rules-studio/root/usr/libexec/openclash-rules-studio/lib/version"

class VersionTest < Minitest::Test
  def test_version_key_parses_release_tags
    assert_equal [0, 1, 1, 19], OpenclashRulesStudio.version_key("v0.1.1-r19")
    assert_equal [0, 1, 1, 0], OpenclashRulesStudio.version_key("0.1.1")
    assert_nil OpenclashRulesStudio.version_key("latest")
  end

  def test_update_available_compares_release_numbers
    assert OpenclashRulesStudio.update_available?("v0.1.1-r20", "0.1.1-r19")
    refute OpenclashRulesStudio.update_available?("v0.1.1-r19", "0.1.1-r19")
    refute OpenclashRulesStudio.update_available?("v0.1.1-r18", "0.1.1-r19")
    refute OpenclashRulesStudio.update_available?("garbage", "0.1.1-r19")
  end
end
