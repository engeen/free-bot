module FreeBot
  class Conversation < ActiveRecord::Base
    belongs_to :user, class_name: FreeBot.config.user_class.to_s
    has_many :messages, -> { order(:id) }, class_name: "FreeBot::Message", dependent: :destroy
    validates :title, presence: true, length: { maximum: 160 }
    before_create { self.token ||= SecureRandom.uuid }

    def clarify!(text, turn:)
      unless text.is_a?(String) && text.present? && text.size <= 32_000
        raise ArgumentError, "Введите уточнение длиной до 32 000 символов"
      end
      transaction do
        active = messages.where(turn_token: turn, role: "assistant", status: "running", accepting_updates: true)
        raise Busy, "Ход уже завершён. Отправьте текст следующим сообщением." unless turn.present? && active.update_all(updated_at: Time.current) == 1
        messages.create!(role: "user", status: "queued", turn_token: turn, content: text)
      end
    end

    def ask!(text, images: [], files: [], answer_to: nil, &listener)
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
          stale.update!(status: "failed", accepting_updates: false)
          messages.where(turn_token: stale.turn_token, status: "queued").update_all(status: "failed")
        end
        pending = messages.find_by(status: "awaiting_user")
        if pending&.id != answer_to
          raise Busy, "Вопрос изменился. Обновите диалог."
        end
        perform_turn(runner, text, attachments, documents, pending, &listener)
      end
    end

    private

    def perform_turn(runner, text, attachments, documents, pending, &listener)
      question = answer = nil
      begin
        transaction do
          turn = SecureRandom.uuid
          question = messages.create!(turn_token: turn, role: "user", content: text, images: attachments, files: documents)
          answer = messages.create!(turn_token: turn, role: "assistant", status: "running", accepting_updates: true, content: "")
          update!(title: text.squish.presence&.truncate(64) || (documents.empty? ? "Изображения" : "Файлы")) if title == "Новый диалог"
          touch
        end
      rescue ActiveRecord::RecordNotUnique
        raise Busy, "В этом диалоге уже готовится ответ"
      end
      begin
        listener&.call(:started, {turn: answer.turn_token})
        result = runner.call(text, turn: answer.turn_token, images: question.images, files: question.files, on_artifact: answer.method(:attach_model_file!), interaction: answer, pending: pending, &listener)
        runner.import(answer)
        if result.is_a?(Runner::PendingQuestion)
          answer.update!(content: result.data.fetch("question"), question_data: result.data, status: "awaiting_user", accepting_updates: false)
        else
          answer.update!(content: result, status: "complete", accepting_updates: false)
        end
        touch
      ensure
        if answer.status == "running"
          answer.update!(status: "failed", accepting_updates: false)
          messages.where(turn_token: answer.turn_token, status: "queued").update_all(status: "failed")
          runner.import(answer)
        end
      end
      if answer.status == "awaiting_user"
        listener&.call(:awaiting_user, {message_id: answer.id, text: answer.content, choices: answer.question_data["choices"]})
      else
        listener&.call(:done, {message_id: answer.id, text: answer.content})
      end
      answer
    end
  end
end
