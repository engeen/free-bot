module FreeBot
  class Message < ActiveRecord::Base
    MAX_IMAGES = 5
    MAX_IMAGE_BYTES = 5.megabytes
    IMAGE_TYPES = %w[image/jpeg image/png image/webp image/gif].freeze

    TEXT_TYPES = {".txt" => "text/plain", ".md" => "text/markdown", ".csv" => "text/csv", ".json" => "application/json"}.freeze
    has_many_attached :files
    has_many_attached :images

    def attach_model_file!(artifact)
      encoded = artifact.fetch("data")
      raise AgentError, "Слишком большой файл результата" if encoded.bytesize > 28.megabytes
      io = StringIO.new(Base64.strict_decode64(encoded))
      mime = artifact.fetch("content_type")
      name = File.basename(artifact.fetch("filename"))
      if mime == "image/png" && Marcel::MimeType.for(io) == mime
        target = images
      elsif TEXT_TYPES[File.extname(name).downcase] == mime && io.string.dup.force_encoding("UTF-8").valid_encoding?
        target = files
      else
        raise AgentError, "Неизвестный формат результата модели"
      end
      io.rewind
      target.attach(io: io, filename: name, content_type: mime, identify: false)
    end

    belongs_to :conversation, class_name: "FreeBot::Conversation"
    has_many :api_requests, -> { order(:started_at) }, class_name: "FreeBot::ApiRequest", dependent: :delete_all
    validates :role, inclusion: { in: %w[user assistant] }
    validates :status, inclusion: { in: %w[complete running failed] }
  end
end
