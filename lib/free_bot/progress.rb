module FreeBot
  module Progress
    def self.description(kind, data)
      return unless kind == "tool_start"
      if data["name"] == "ask_model"
        return case data["operation"]
        when "image_edit" then I18n.t("free_bot.editing_the_image")
        when "decisions" then I18n.t("free_bot.evaluating_options")
        else I18n.t("free_bot.analyzing_the_request")
        end
      end
      data["description"].to_s.strip.presence ||
        (I18n.t("free_bot.searching_your_documents") if data["name"] == "Knowledge__search_documents")
    end

    def self.label(kind, data)
      case kind
      when "model_call" then I18n.t("free_bot.contacting_the_model")
      when "tool_start" then description(kind, data) || I18n.t("free_bot.calling_a_tool")
      when "tool_end"
        data["result"].to_s.start_with?("bash: blocked by hook:") ? I18n.t("free_bot.tool_call_blocked") : I18n.t("free_bot.tool_call_completed")
      when "restart" then I18n.t("free_bot.restarting_the_agent")
      end
    end
  end
end
