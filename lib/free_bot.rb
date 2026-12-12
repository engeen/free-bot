require_relative "free_bot/progress"
require_relative "free_bot/sse"
require "rails"
require "active_record"
require "active_storage/engine"
require "securerandom"

module FreeBot
  class Busy < StandardError; end
  class AgentError < StandardError; end

  class Configuration
    attr_accessor :user_class, :project_class, :executable, :data_root, :agent_config, :timeout, :allow_shell, :credential_resolver, :connections_resolver, :model_catalog_resolver, :session_resolver, :mcp_resolver, :docker_image
    def initialize
      @user_class = "User"
      @executable = "free-agent"
      @allow_shell = true
      @timeout = 180
      @docker_image = "free-bot-sandbox:local"
      @agent_config = {}
    end
  end

  def self.config
    @config ||= Configuration.new
  end

  def self.configure
    yield config
  end

  def self.start!(user:, title: I18n.t("free_bot.new_conversation"), settings: config.agent_config, credential_profile: nil, project: nil)
    attributes = project ? { project: project } : {}
    Conversation.create!(**attributes, user: user, title: title, agent_settings: settings.stringify_keys, credential_profile: credential_profile)
  end

  def self.for(user)
    Conversation.where(user: user).order(updated_at: :desc, id: :desc)
  end

  class Engine < Rails::Engine
    isolate_namespace FreeBot
  end
end
