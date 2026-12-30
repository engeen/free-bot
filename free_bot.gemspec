Gem::Specification.new do |s|
  s.name = "free_bot"
  s.version = "0.1.0"
  s.summary = "Rails engine for conversations with the free-agent CLI"
  s.authors = ["free-bot contributors"]
  s.license = "LicenseRef-MITNC-1.1"
  s.files = Dir["app/**/*", "lib/**/*", "config/locales/*.yml", "README.md", "LICENSE"].select { |p| File.file?(p) }
  s.required_ruby_version = ">= 3.2"
  s.add_dependency "rails", ">= 8.0", "< 9"
end
