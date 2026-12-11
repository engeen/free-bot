module FreeBot
  class ApiRequest < ActiveRecord::Base
    belongs_to :message, class_name: "FreeBot::Message"
  end
end
