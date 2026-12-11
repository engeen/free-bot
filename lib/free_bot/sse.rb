require "json"

module FreeBot
  module SSE
    def self.write(stream, event, payload)
      raise ArgumentError, "Invalid SSE event" unless %w[started progress delta awaiting_user done error].include?(event.to_s)
      stream.write("event: #{event}\ndata: #{JSON.generate(payload)}\n\n")
    end
  end
end
