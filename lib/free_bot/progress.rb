module FreeBot
  module Progress
    def self.description(kind, data)
      return unless kind == "tool_start"
      if data["name"] == "ask_model"
        return case data["operation"]
        when "image_edit" then "Редактирую изображение"
        when "decisions" then "Оцениваю варианты"
        else "Анализирую запрос"
        end
      end
      data["description"].to_s.strip.presence ||
        ("Ищу рекомендации в ваших документах" if data["name"] == "Knowledge__search_documents")
    end

    def self.label(kind, data)
      case kind
      when "model_call" then "Обращение к модели"
      when "tool_start" then description(kind, data) || "Вызов инструмента"
      when "tool_end"
        data["result"].to_s.start_with?("bash: blocked by hook:") ? "Вызов инструмента заблокирован" : "Вызов инструмента завершён"
      when "restart" then "Перезапуск агента"
      end
    end
  end
end
