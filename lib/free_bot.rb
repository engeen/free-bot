require_relative "free_bot/progress"
require_relative "free_bot/sse"
require "rails"
require "active_record"
require "active_storage/engine"
require "securerandom"

module FreeBot
  class Busy < StandardError; end
  class AgentError < StandardError
    attr_reader :failure

    def initialize(message, failure: nil)
      @failure = failure || {"message" => message}
      super(message)
    end

    def self.localized(key, **args)
      new(description(key, **args), failure: {"key" => key, "args" => args.stringify_keys})
    end

    def self.description(key, **args)
      if key == "gateway_quota_exceeded" && args[:quota].is_a?(Hash)
        quota = args[:quota]
        return I18n.t("free_bot.provider_quota") if quota["scope"] == "provider"
        if %w[user project].include?(quota["scope"]) && quota["key"].to_s.match?(/\A(cost_usd|requests|tokens)_(daily|monthly)\z/) &&
            quota.values_at("limit", "used", "requested", "reset_at").all? { |n| n.is_a?(Numeric) }
          amounts = quota.slice("limit", "used", "requested").transform_values do |value|
            quota["key"].start_with?("cost_usd") ? "$" + format("%.8f", value).sub(/0{1,6}\z/, "") : value.to_i.to_s
          end
          amounts["requested"] = "≈" + amounts["requested"] if quota["reconstructed"]
          return I18n.t("free_bot.quota.detail", **amounts.symbolize_keys,
            owner: I18n.t("free_bot.quota.#{quota["scope"]}"),
            metric: I18n.t("free_bot.quota.#{quota["key"]}"),
            reset: Time.at(quota["reset_at"]).utc.strftime("%Y-%m-%d %H:%M UTC"))
        end
      end
      I18n.t("free_bot.#{key}", **args)
    end
  end

  class Configuration
    attr_accessor :user_class, :project_class, :executable, :data_root, :agent_config, :timeout, :gateway_turn_timeout, :allow_shell, :credential_resolver, :connections_resolver, :model_catalog_resolver, :session_resolver, :mcp_resolver, :docker_image
    def initialize
      @user_class = "User"
      @executable = "free-agent"
      @allow_shell = true
      @timeout = 600
      @gateway_turn_timeout = 900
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
