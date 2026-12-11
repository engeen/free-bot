require "free_bot/runner"

module FreeBot
  class Conversation < ActiveRecord::Base
    belongs_to :user, class_name: FreeBot.config.user_class.to_s
    has_many :messages, -> { order(:id) }, class_name: "FreeBot::Message", dependent: :delete_all
    validates :title, presence: true, length: { maximum: 160 }
    before_create { self.token ||= SecureRandom.uuid }

    def ask!(text, &listener)
      raise ArgumentError, "Введите сообщение" if text.blank?
      raise ArgumentError, "Сообщение длиннее 32 000 символов" if text.length > 32_000
      runner = Runner.new(self)
      runner.synchronize do
        reload
        # The previous Rails process may have stopped between spawn and persistence.
        messages.where(status: "running").each do |stale|
          runner.import(stale) if stale.turn_token
          stale.update!(status: "failed")
        end
        perform_turn(runner, text, &listener)
      end
    end

    private

    def perform_turn(runner, text, &listener)
      answer = nil
      begin
        transaction do
          turn = SecureRandom.uuid
          messages.create!(turn_token: turn, role: "user", content: text)
          answer = messages.create!(turn_token: turn, role: "assistant", status: "running", content: "")
          update!(title: text.squish.truncate(64)) if title == "Новый диалог"
          touch
        end
      rescue ActiveRecord::RecordNotUnique
        raise Busy, "В этом диалоге уже готовится ответ"
      end
      begin
        result = runner.call(text, turn: answer.turn_token, &listener)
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
