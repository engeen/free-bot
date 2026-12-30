require "fileutils"
require "base64"
require "json"
require "open3"
require "free_bot/audit_import"
require "free_bot/progress"
require "timeout"

module FreeBot
  class Runner
    def initialize(conversation)
      @conversation = conversation
      root = FreeBot.config.data_root || Rails.root.join("storage/free_bot")
      @directory = File.expand_path(File.join(root.to_s, conversation.token))
    end

    def synchronize
      FileUtils.mkdir_p(@directory, mode: 0o700)
      File.open(File.join(@directory, "turn.lock"), File::RDWR | File::CREAT, 0o600) do |file|
        raise Busy, I18n.t("free_bot.busy") unless file.flock(File::LOCK_EX | File::LOCK_NB)
        yield
      end
    end

    def import(answer)
      id = @conversation.agent_session_id
      return unless id.to_s.match?(/\A[\w-]+\z/) && answer.turn_token.to_s.match?(/\A[0-9a-f-]{36}\z/)
      AuditImport.call(answer, File.join(@directory, "agent", "sessions", id, "audit-#{answer.turn_token}.jsonl"))
    end

    TurnTimeout = Class.new(Timeout::Error)
    PendingQuestion = Struct.new(:data)

    def call(prompt, turn: nil, images: [], files: [], on_artifact: nil, interaction: nil, pending: nil)
      cfg = FreeBot.config
      home = File.join(@directory, "agent")
      work = File.join(@directory, "work")
      FileUtils.mkdir_p([home, work], mode: 0o700)
      policy = {"snapshots" => false, "bash_enabled" => cfg.allow_shell}.merge((@conversation.agent_settings || cfg.agent_config).stringify_keys)
      policy["bash_enabled"] = false unless cfg.allow_shell
      runtime = cfg.session_resolver&.call(@conversation)
      policy.merge!(runtime.fetch(:settings)) if runtime
      if policy["bash_enabled"]
        policy["docker_image"] ||= cfg.docker_image
        raise AgentError, I18n.t("free_bot.specify_a_docker_image_for_bash") if policy["docker_image"].blank?
      end
      if !runtime && cfg.connections_resolver
        policy["connection"] = @conversation.credential_profile || "default"
        policy["model_catalog"] = cfg.model_catalog_resolver.call if cfg.model_catalog_resolver
      end
      File.write(File.join(home, "config.json"), JSON.generate(policy), perm: 0o600)
      auth = File.join(home, "auth.json")
      File.unlink(auth) if File.exist?(auth) # Remove legacy per-conversation copies.
      argv = [cfg.executable.to_s, "--json", "--context-mode", "programmatic"]
      if runtime
        %w[provider api_base model system_prompt].each do |key|
          argv.concat(["--#{key.tr('_', '-')}", policy.fetch(key)])
        end
      end
      argv.concat(["--resume", @conversation.agent_session_id]) if @conversation.agent_session_id.present?
      argv << "--control-stdio" if interaction
      argv.concat(["--answer-call", pending.question_data.fetch("call_id")]) if pending
      if images.any? || files.any?
        urls = images.map { |image| "data:#{image.content_type};base64,#{Base64.strict_encode64(image.download)}" }
        documents = files.map do |file|
          {filename: file.filename.to_s, file_data: "data:#{file.content_type};base64,#{Base64.strict_encode64(file.download)}"}
        end
        prompt = JSON.generate(text: prompt, images: urls, files: documents)
        argv << "--prompt-json"
      end
      argv.concat(prompt.nil? ? ["--resume-turn"] : ["-p", "-"])
      env = ENV.to_h.slice("PATH", "LANG", "LC_ALL", "TMPDIR", "SSL_CERT_FILE", "SSL_CERT_DIR")
      env.merge!("FREE_BOT_MANAGED_SESSION" => "1", "HOME" => @directory, "FREE_AGENT_HOME" => home, "FREE_AGENT_RUBY" => RbConfig.ruby)
      if policy["docker_image"]
        env.merge!(ENV.to_h.slice("DOCKER_HOST", "DOCKER_CONTEXT"))
        env["DOCKER_CONFIG"] = ENV.fetch("DOCKER_CONFIG") { File.expand_path("~/.docker") }
      end
      if cfg.mcp_resolver
        servers = cfg.mcp_resolver.call(@conversation)
        env["FREE_AGENT_MCP"] = JSON.generate(servers) if servers.present?
      end
      result = nil
      if runtime || cfg.connections_resolver
        connections = runtime ? runtime.fetch(:connections) : cfg.connections_resolver.call
        selected = connections[policy.fetch("connection")]
        unless selected && selected["provider"] == policy["provider"] && selected["api_base"] == policy["api_base"]
          raise AgentError, I18n.t("free_bot.invalid_primary_connection")
        end
        env["FREE_AGENT_CONNECTIONS"] = JSON.generate(connections)
      elsif cfg.credential_resolver
        credentials = cfg.credential_resolver.call(@conversation.credential_profile, policy)
        if credentials
          env["FREE_BOT_PROVIDER_KEY"] = credentials.fetch("api_key")
          env["FREE_BOT_PROVIDER_LOGIN"] = credentials["login"]
          argv.insert(1, "--api-key-env", "FREE_BOT_PROVIDER_KEY", "--provider", policy.fetch("provider"), "--api-base", policy.fetch("api_base"))
        end
      end
      env["FA_GATEWAY_TOKEN"] = runtime[:gateway_token] if runtime && runtime[:gateway_token]
      env["FREE_AGENT_AUDIT_TURN"] = turn if turn
      input, output, process = Open3.popen2(env, *argv, chdir: work, pgroup: true, unsetenv_others: true, err: File::NULL)
      begin
        gateway = policy["gateway"] && policy["gateway"].fetch("enabled", true)
        active_timeout = runtime&.dig(:timeout) || cfg.timeout
        turn_timeout = gateway ? (runtime&.dig(:gateway_turn_timeout) || cfg.gateway_turn_timeout) : active_timeout
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        deadline = started + active_timeout
        turn_deadline = started + turn_timeout
        waiting_since = nil
        Timeout.timeout(turn_timeout, gateway ? TurnTimeout : nil) do
          if interaction
            unless prompt.nil?
              input.puts(JSON.generate(prompt))
              input.flush
            end
          else
            input.write(prompt)
            input.close
          end
          loop do
            # The gateway enforces its queue policy per request. Only the outer
            # turn deadline runs while the CLI is waiting for admission.
            remaining = deadline - (waiting_since || Process.clock_gettime(Process::CLOCK_MONOTONIC))
            raise Timeout::Error if remaining <= 0
            # Do not arm two timers for the same deadline.
            line = if !waiting_since && deadline < turn_deadline
              Timeout.timeout(remaining, Timeout::Error) { output.gets }
            else
              output.gets
            end
            break unless line
            event = JSON.parse(line)
            if gateway && event["type"] == "gateway_waiting"
              waiting_since ||= Process.clock_gettime(Process::CLOCK_MONOTONIC)
            elsif waiting_since && %w[gateway_started gateway_error].include?(event["type"])
              deadline += Process.clock_gettime(Process::CLOCK_MONOTONIC) - waiting_since
              waiting_since = nil
            end
            case event.fetch("type")
            when "session" then @conversation.update!(agent_session_id: event.fetch("id"))
            when "input_checkpoint"
              updates = interaction.checkpoint!(event.fetch("closing"))
              input.puts(JSON.generate(updates: updates))
              input.flush
            when "question_answered"
              pending.update!(status: "complete") if pending && pending.question_data.fetch("call_id") == event.fetch("call_id")
            when "clarifications_received"
              interaction.acknowledge!(event.fetch("ids"))
            when "awaiting_user"
              result = PendingQuestion.new(event.slice("call_id", "question", "choices"))
            when "gateway_waiting", "gateway_started"
              kind = event.fetch("type")
              text = I18n.t("free_bot.#{kind}", seconds: event["seconds"])
              yield(:progress, {text: text, kind: kind, seconds: event["seconds"], model: event["model"]}) if block_given?
            when "gateway_error"
              code = event["code"]
              code = "unavailable" unless %w[rate_limited quota_exceeded unpriced provider_error request_too_large].include?(code)
              args = {seconds: event["seconds"]}
              args[:quota] = event["quota"] if code == "quota_exceeded" && event["quota"]
              raise AgentError.localized("gateway_#{code}", **args)
            when "delta" then yield(:delta, { text: event.fetch("text") }) if block_given?
            when "artifact" then on_artifact&.call(event)
            when "result" then result = event.fetch("text")
            else
              if block_given? && (label = Progress.label(event["type"], event))
                kind = Progress.description(event["type"], event) ? "action" : "status"
                yield(:progress, { text: label, kind: kind })
              end
            end
          end
          remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          raise Timeout::Error if remaining <= 0 || !process.join(remaining)
          raise AgentError, I18n.t("free_bot.reply_failed") unless process.value.success? && (result.is_a?(String) || result.is_a?(PendingQuestion))
        end
      ensure
        input.close unless input.closed?
        output.close
        if process.alive?
          Process.kill("KILL", -process.pid) rescue nil
          process.join
        end
      end
      result
    rescue TurnTimeout
      raise AgentError.localized("turn_timed_out", seconds: turn_timeout)
    rescue Timeout::Error
      raise AgentError.localized("the_agent_timed_out", seconds: active_timeout)
    rescue JSON::ParserError, KeyError, SystemCallError => e
      raise AgentError, I18n.t("free_bot.cli_connection_error_error", error: e.class)
    end
  end
end
