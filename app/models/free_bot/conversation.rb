require "free_bot/runner"

module FreeBot
  class Conversation < ActiveRecord::Base
    belongs_to :user, class_name: FreeBot.config.user_class.to_s
    has_many :messages, -> { order(:id) }, class_name: "FreeBot::Message", dependent: :destroy
    validates :title, presence: true, length: { maximum: 160 }
    before_create { self.token ||= SecureRandom.uuid }

    def ask!(text, images: [], files: [], &listener)
      raise ArgumentError, "Введите сообщение" if text.blank? && images.empty? && files.empty?
      raise ArgumentError, "Сообщение длиннее 32 000 символов" if text.length > 32_000
      raise ArgumentError, "Можно прикрепить до 5 файлов" if images.size + files.size > Message::MAX_IMAGES
      attachments = images.map do |file|
        raise ArgumentError, "Ожидался файл изображения" unless file.respond_to?(:tempfile) && file.respond_to?(:original_filename)
        raise ArgumentError, "Одно изображение может занимать до 5 МБ" if file.size > Message::MAX_IMAGE_BYTES
        type = Marcel::MimeType.for(file.tempfile)
        raise ArgumentError, "Поддерживаются JPEG, PNG, WebP и GIF" unless Message::IMAGE_TYPES.include?(type)
        file.tempfile.rewind
        {io: file.tempfile, filename: file.original_filename, content_type: type, identify: false}
      end
      documents = files.map do |file|
        raise ArgumentError, "Ожидался файл" unless file.respond_to?(:tempfile) && file.respond_to?(:original_filename)
        raise ArgumentError, "Файл может занимать до 5 МБ" if file.size > Message::MAX_IMAGE_BYTES
        type = Marcel::MimeType.for(file.tempfile)
        unless type == "application/pdf"
          type = Message::TEXT_TYPES[File.extname(file.original_filename).downcase]
          file.tempfile.rewind
          bytes = file.tempfile.read.force_encoding("UTF-8")
          raise ArgumentError, "Поддерживаются PDF и текстовые файлы UTF-8" unless type && bytes.valid_encoding? && !bytes.include?("\0")
        end
        file.tempfile.rewind
        {io: file.tempfile, filename: file.original_filename, content_type: type, identify: false}
      end
      runner = Runner.new(self)
      runner.synchronize do
        reload
        # The previous Rails process may have stopped between spawn and persistence.
        messages.where(status: "running").each do |stale|
          runner.import(stale) if stale.turn_token
          stale.update!(status: "failed")
        end
        perform_turn(runner, text, attachments, documents, &listener)
      end
    end

    private

    def perform_turn(runner, text, attachments, documents, &listener)
      question = answer = nil
      begin
        transaction do
          turn = SecureRandom.uuid
          question = messages.create!(turn_token: turn, role: "user", content: text, images: attachments, files: documents)
          answer = messages.create!(turn_token: turn, role: "assistant", status: "running", content: "")
          update!(title: text.squish.presence&.truncate(64) || (documents.empty? ? "Изображения" : "Файлы")) if title == "Новый диалог"
          touch
        end
      rescue ActiveRecord::RecordNotUnique
        raise Busy, "В этом диалоге уже готовится ответ"
      end
      begin
        result = runner.call(text, turn: answer.turn_token, images: question.images, files: question.files, on_artifact: answer.method(:attach_model_file!), &listener)
        runner.import(answer)
        answer.update!(content: result, status: "complete")
        touch
      ensure
        if answer.status == "running"
          answer.update!(status: "failed")
          runner.import(answer)
        end
      end
      listener&.call(:done, { message_id: answer.id, text: answer.content })
      answer
    end
  end
end
