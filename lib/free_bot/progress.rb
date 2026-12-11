module FreeBot
  module Progress
    def self.label(kind, data)
      case kind
      when "model_call" then "Обращение к модели"
      when "tool_start" then data["description"].to_s.strip.presence || "Вызов инструмента"
      when "tool_end"
        data["result"].to_s.start_with?("bash: blocked by hook:") ? "Вызов инструмента заблокирован" : "Вызов инструмента завершён"
      when "restart" then "Перезапуск агента"
      end
    end
  end
end
