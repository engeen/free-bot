module FreeBot
  class Message < ActiveRecord::Base
    belongs_to :conversation, class_name: "FreeBot::Conversation"
    validates :role, inclusion: { in: %w[user assistant] }
    validates :status, inclusion: { in: %w[complete running failed] }
  end
end
