require_relative "free_bot/sse"
require "rails/engine"
require "active_record"
require "securerandom"

module FreeBot
  class Busy < StandardError; end
  class AgentError < StandardError; end

  class Configuration
    attr_accessor :user_class, :executable, :data_root, :agent_config, :credentials_file, :timeout
    def initialize
      @user_class = "User"
      @executable = ENV.fetch("FREE_AGENT_BIN", "free-agent")
      @timeout = 180
      @agent_config = {}
    end
  end

  def self.config
    @config ||= Configuration.new
  end

  def self.configure
    yield config
  end

  def self.start!(user:, title: "Новый диалог")
    Conversation.create!(user: user, title: title)
  end

  def self.for(user)
    Conversation.where(user: user).order(updated_at: :desc, id: :desc)
  end

  class Engine < Rails::Engine
    isolate_namespace FreeBot
  end
end
