module OpenclashRulesStudio
  # Keep in sync with PKG_VERSION/PKG_RELEASE in the package Makefile
  # and the ?v= cache strings in the frontend.
  VERSION = "0.1.1-r22"
  REPOSITORY = "RainHuih/openclash-rules-studio"

  module_function

  # "v0.1.1-r19" / "0.1.1-r19" -> [0, 1, 1, 19]; nil when unparsable.
  def version_key(value)
    match = value.to_s.strip.match(/\Av?(\d+)\.(\d+)\.(\d+)(?:-r(\d+))?\z/)
    return nil unless match

    [match[1].to_i, match[2].to_i, match[3].to_i, match[4].to_i]
  end

  def update_available?(latest_tag, current = VERSION)
    latest = version_key(latest_tag)
    installed = version_key(current)
    return false unless latest && installed

    (latest <=> installed) == 1
  end
end
