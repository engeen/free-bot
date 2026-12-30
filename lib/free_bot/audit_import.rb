module FreeBot
  class AuditImport
    def self.call(answer, path)
      return unless File.file?(path)
      attempts = {}
      actions = []
      File.foreach(path) do |line|
        next unless line.end_with?("\n")
        event = JSON.parse(line)
        case event.fetch("kind")
        when "request"
          attempts[event.fetch("id")] = {model: event["model"], endpoint: event["endpoint"], http_method: event["method"],
            started_at: event["time"], request_body: event["request"]}
        when "gateway_denied"
          attempts.delete(event.fetch("id"))
          actions << event
        when "response"
          row = attempts.fetch(event.fetch("id"))
          row[:model] = event["model"] if event["model"]
          row.merge!(status: event["status"], response_body: event["response"],
            error: event["error"], duration_ms: event["duration_ms"], usage: event["usage"])
        else
          actions << event
        end
      end
      answer.transaction do
        attempts.each do |id, attributes|
          answer.api_requests.find_or_initialize_by(attempt_id: id).update!(attributes)
        end
        totals = attempts.values.group_by { |a| a.fetch(:model) }.transform_values do |rows|
          values = rows.filter_map { |r| r[:usage] }
          %w[input cached output cost_usd].to_h { |k| [k, values.sum { |v| v[k] || 0 }] }.merge(
            "unknown_tokens" => rows.size - values.size, "unknown_cost" => rows.size - values.count { |v| v["cost_usd"] })
        end
        answer.update!(actions: actions)
        answer.conversation.messages.where(turn_token: answer.turn_token).update_all(usage_by_model: totals)
      end
    end
  end
end
