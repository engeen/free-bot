module FreeBot
  class Message < ActiveRecord::Base
    MAX_IMAGES = 5
    MAX_IMAGE_BYTES = 5.megabytes
    IMAGE_TYPES = %w[image/jpeg image/png image/webp image/gif].freeze

    has_many_attached :images
    belongs_to :conversation, class_name: "FreeBot::Conversation"
    has_many :api_requests, -> { order(:started_at) }, class_name: "FreeBot::ApiRequest", dependent: :delete_all
    validates :role, inclusion: { in: %w[user assistant] }
    validates :status, inclusion: { in: %w[complete running failed] }
  end
end
