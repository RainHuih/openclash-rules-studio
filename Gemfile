# Test-only dependencies. The plugin runtime itself uses only the Ruby
# standard library shipped on the router (plus compat shims in runtime.rb).
source "https://rubygems.org"

ruby ">= 3.0"

group :test do
  # Pinned below 6: tests use minitest/mock, which Minitest 6 removed.
  gem "minitest", "~> 5.20"
  # tests/backend/fixtures/fake-controller-server is a WEBrick server;
  # webrick left the Ruby standard library in 3.0.
  gem "webrick"
end
