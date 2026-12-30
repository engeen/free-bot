module FreeBot
  class Message < ActiveRecord::Base
    MAX_IMAGES = 5
    MAX_IMAGE_BYTES = 5.megabytes
    IMAGE_TYPES = %w[image/jpeg image/png image/webp image/gif].freeze

    TEXT_TYPES = {".txt" => "text/plain", ".md" => "text/markdown", ".csv" => "text/csv", ".json" => "application/json"}.freeze
    has_many_attached :files
    has_many_attached :images

    def failure_description
      return failure["message"] if failure&.key?("message")
      if failure&.key?("key")
        return failure_label(failure["key"], **failure.fetch("args", {}).symbolize_keys)
      end
      denial = Array(actions).reverse.find { |action| action["kind"] == "gateway_denied" }
      data = denial&.fetch("data", {}) || {}
      if %w[rate_limited quota_exceeded request_too_large unpriced unavailable provider_error].include?(data["code"])
        failure_label("gateway_#{data["code"]}", seconds: data["seconds"], quota: data["quota"])
      end
    end

    private def failure_label(key, **args)
      if key == "gateway_rate_limited" && args[:seconds].present?
        return I18n.t("free_bot.rate_limit_history", seconds: args[:seconds])
      end
      AgentError.description(key, **args)
    end

    def attach_model_file!(artifact)
      encoded = artifact.fetch("data")
      raise AgentError, I18n.t("free_bot.the_output_file_is_too_large") if encoded.bytesize > 28.megabytes
      io = StringIO.new(Base64.strict_decode64(encoded))
      mime = artifact.fetch("content_type")
      name = File.basename(artifact.fetch("filename"))
      if mime == "image/png" && Marcel::MimeType.for(io) == mime
        target = images
      elsif TEXT_TYPES[File.extname(name).downcase] == mime && io.string.dup.force_encoding("UTF-8").valid_encoding?
        target = files
      else
        raise AgentError, I18n.t("free_bot.unknown_model_output_format")
      end
      io.rewind
      target.attach(io: io, filename: name, content_type: mime, identify: false)
    end

    def checkpoint!(closing)
      transaction do
        # Take the write lock before reading the queue so a final checkpoint and
        # a concurrent submission agree on whether this turn still accepts input.
        update_columns(accepting_updates: !closing)
        updates = conversation.messages.where(turn_token: turn_token, status: "queued").pluck(:id, :content)
        update_columns(accepting_updates: true) if closing && updates.any?
        updates.map { |id, text| {id: id, text: text} }
      end
    end

    def acknowledge!(ids)
      conversation.messages.where(turn_token: turn_token, status: "queued", id: ids).update_all(status: "complete")
    end

    belongs_to :conversation, class_name: "FreeBot::Conversation"
    has_many :api_requests, -> { order(:started_at) }, class_name: "FreeBot::ApiRequest", dependent: :delete_all
    validates :role, inclusion: { in: %w[user assistant] }
    validates :status, inclusion: { in: %w[complete running failed awaiting_user queued] }
  end
end
