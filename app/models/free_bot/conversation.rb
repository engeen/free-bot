module FreeBot
  class Conversation < ActiveRecord::Base
    belongs_to :user, class_name: FreeBot.config.user_class.to_s
    belongs_to :project, class_name: FreeBot.config.project_class, optional: true if FreeBot.config.project_class.present?
    has_many :messages, -> { order(:id) }, class_name: "FreeBot::Message", dependent: :destroy
    validates :title, presence: true, length: { maximum: 160 }
    before_create { self.token ||= SecureRandom.uuid }

    def clarify!(text, turn:)
      unless text.is_a?(String) && text.present? && text.size <= 32_000
        raise ArgumentError, I18n.t("free_bot.invalid_clarification")
      end
      transaction do
        active = messages.where(turn_token: turn, role: "assistant", status: "running", accepting_updates: true)
        raise Busy, I18n.t("free_bot.finished_turn") unless turn.present? && active.update_all(updated_at: Time.current) == 1
        messages.create!(role: "user", status: "queued", turn_token: turn, content: text)
      end
    end

    def ask!(text, images: [], files: [], answer_to: nil, &listener)
      raise ArgumentError, I18n.t("free_bot.enter_a_message") if text.blank? && images.empty? && files.empty?
      raise ArgumentError, I18n.t("free_bot.message_length") if text.length > 32_000
      raise ArgumentError, I18n.t("free_bot.you_can_attach_up_to_5_files") if images.size + files.size > Message::MAX_IMAGES
      attachments = images.map do |file|
        raise ArgumentError, I18n.t("free_bot.expected_an_image_file") unless file.respond_to?(:tempfile) && file.respond_to?(:original_filename)
        raise ArgumentError, I18n.t("free_bot.each_image_must_be_5_mb_or_smaller") if file.size > Message::MAX_IMAGE_BYTES
        type = Marcel::MimeType.for(file.tempfile)
        raise ArgumentError, I18n.t("free_bot.supported_image_formats") unless Message::IMAGE_TYPES.include?(type)
        file.tempfile.rewind
        {io: file.tempfile, filename: file.original_filename, content_type: type, identify: false}
      end
      documents = files.map do |file|
        raise ArgumentError, I18n.t("free_bot.expected_a_file") unless file.respond_to?(:tempfile) && file.respond_to?(:original_filename)
        raise ArgumentError, I18n.t("free_bot.files_must_be_5_mb_or_smaller") if file.size > Message::MAX_IMAGE_BYTES
        type = Marcel::MimeType.for(file.tempfile)
        unless type == "application/pdf"
          type = Message::TEXT_TYPES[File.extname(file.original_filename).downcase]
          file.tempfile.rewind
          bytes = file.tempfile.read.force_encoding("UTF-8")
          raise ArgumentError, I18n.t("free_bot.supported_file_formats") unless type && bytes.valid_encoding? && !bytes.include?("\0")
        end
        file.tempfile.rewind
        {io: file.tempfile, filename: file.original_filename, content_type: type, identify: false}
      end
      runner = Runner.new(self)
      runner.synchronize do
        reload
        recover_interrupted_turns(runner)
        pending = messages.find_by(status: "awaiting_user")
        if pending&.id != answer_to
          raise Busy, I18n.t("free_bot.stale_question")
        end
        perform_turn(runner, text, attachments, documents, pending, &listener)
      end
    end

    def resumable_answer
      return if agent_session_id.blank?
      answer = messages.where(role: "assistant").last
      answer if answer&.status == "failed" && Array(answer.actions).any? { |event| event["kind"] == "model_call" }
    end

    def resume_reply!(message_id, &listener)
      runner = Runner.new(self)
      runner.synchronize do
        reload
        recover_interrupted_turns(runner)
        unless resumable_answer&.id == message_id && message_id.present? && !messages.exists?(status: "awaiting_user")
          raise Busy, I18n.t("free_bot.finished_turn")
        end
        perform_turn(runner, nil, [], [], nil, &listener)
      end
    end

    # A disconnected client can resume polling after the worker handling its turn exited.
    def refresh_turn_status!
      return unless messages.exists?(status: "running")
      runner = Runner.new(self)
      runner.synchronize { recover_interrupted_turns(runner) }
    rescue Busy
      # A live turn owns the lock and will persist its own terminal status.
      nil
    end

    private

    def recover_interrupted_turns(runner)
      transaction do
        messages.where(status: "running").each do |stale|
          runner.import(stale) if stale.turn_token
          stale.update!(status: "failed", accepting_updates: false, failure: {"key" => "interrupted"})
          messages.where(turn_token: stale.turn_token, status: "queued").update_all(status: "failed")
        end
      end
    end

    def perform_turn(runner, text, attachments, documents, pending, &listener)
      question = answer = nil
      begin
        transaction do
          turn = SecureRandom.uuid
          question = messages.create!(turn_token: turn, role: "user", content: text, images: attachments, files: documents) unless text.nil?
          answer = messages.create!(turn_token: turn, role: "assistant", status: "running", accepting_updates: true, content: "")
          update!(title: text.squish.presence&.truncate(64) || (documents.empty? ? I18n.t("free_bot.images") : I18n.t("free_bot.files"))) if question && I18n.available_locales.any? { |locale| title == I18n.t("free_bot.new_conversation", locale: locale) }
          touch
        end
      rescue ActiveRecord::RecordNotUnique
        raise Busy, I18n.t("free_bot.busy")
      end
      begin
        listener&.call(:started, {turn: answer.turn_token})
        result = runner.call(text, turn: answer.turn_token, images: question&.images || [], files: question&.files || [], on_artifact: answer.method(:attach_model_file!), interaction: answer, pending: pending, &listener)
        runner.import(answer)
        if result.is_a?(Runner::PendingQuestion)
          answer.update!(content: result.data.fetch("question"), question_data: result.data, status: "awaiting_user", accepting_updates: false)
        else
          answer.update!(content: result, status: "complete", accepting_updates: false)
        end
        touch
      rescue AgentError => error
        failure = error.failure
        raise
      ensure
        if answer.status == "running"
          answer.update!(status: "failed", accepting_updates: false, failure: failure || {"key" => "interrupted"})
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
