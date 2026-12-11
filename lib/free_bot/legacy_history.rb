require_relative "runner"

module FreeBot
  module LegacyHistory
    # Older engine versions used one fixed CLI configuration for the entire conversation.
    def self.import(conversation)
      runner = Runner.new(conversation)
      runner.synchronize do
        rows = conversation.messages.where(turn_token: nil).to_a
        return if rows.empty? || conversation.agent_session_id.blank?
        root = FreeBot.config.data_root || Rails.root.join("storage/free_bot")
        dir = File.join(root, conversation.token, "agent", "sessions", conversation.agent_session_id)
        return unless File.file?(File.join(dir, "journal.jsonl"))
        events = File.foreach(File.join(dir, "journal.jsonl")).map { |line| JSON.parse(line) }
        turns = events.slice_before { |event| event["type"] == "user" }.to_a
        cfg = JSON.parse(File.read(File.join(dir, "state.json"))).fetch("config")
        previous = [0, 0, 0]
        previous_cost = 0.0
        rows.each_slice(2).zip(turns).each do |(question, answer), events_for_turn|
          break unless question&.role == "user" && answer&.role == "assistant" && events_for_turn&.first&.dig("text") == question.content
          actions = events_for_turn.filter_map do |event|
            next unless %w[model_call tool_start tool_end restart].include?(event["type"])
            {kind: event["type"], time: event["time"], data: event.except("type", "time")}
          end
          meter = events_for_turn.reverse.find { |e| e["type"] == "meter" }
          totals = meter && meter["text"].match(/total in (\d+) \(cached (\d+)\) out (\d+)/)
          current = totals&.captures&.map(&:to_i)
          cost = meter && meter["text"][/\| \$(\d+\.\d+) \|/, 1]&.to_f
          charge = (cost - previous_cost).round(4) if cost && previous_cost
          usage = if current && previous && cfg["model"]
            delta = current.zip(previous).map { |a,b| a - b }
            {cfg["model"] => %w[input cached output].zip(delta).to_h.merge("cost_usd" => charge || 0, "unknown_cost" => charge ? 0 : 1, "unknown_tokens" => 0)}
          end
          conversation.transaction do
            question.update!(usage_by_model: usage)
            answer.update!(actions: actions, usage_by_model: usage)
          end
          previous = current
          previous_cost = cost
          charge = nil
        end
      end
    end
  end
end
