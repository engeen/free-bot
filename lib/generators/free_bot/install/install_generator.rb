require "rails/generators"
require "rails/generators/active_record"

module FreeBot
  class InstallGenerator < Rails::Generators::Base
    include Rails::Generators::Migration
    namespace "free_bot:install"
    source_root File.expand_path("templates", __dir__)
    class_option :user_class, type: :string, default: "User"
    class_option :project_class, type: :string
    def self.next_migration_number(dirname)
      ActiveRecord::Generators::Base.next_migration_number(dirname)
    end
    def install
      copy_file "sandbox.Dockerfile", "docker/free_bot/Dockerfile"
      template "initializer.rb.tt", "config/initializers/free_bot.rb"
      migration_template "create_free_bot_tables.rb.tt", "db/migrate/create_free_bot_tables.rb"
      migration_template "add_free_bot_interactions.rb.tt", "db/migrate/add_free_bot_interactions.rb"
      migration_template "add_free_bot_audit.rb.tt", "db/migrate/add_free_bot_audit.rb"
      migration_template "add_free_bot_failure.rb.tt", "db/migrate/add_free_bot_failure.rb"
      migration_template "add_free_bot_project.rb.tt", "db/migrate/add_free_bot_project.rb" if options[:project_class].present?
    end
  end
end
