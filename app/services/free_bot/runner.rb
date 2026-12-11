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
        raise Busy, "В этом диалоге уже готовится ответ" unless file.flock(File::LOCK_EX | File::LOCK_NB)
        yield
      end
    end

    def import(answer)
      id = @conversation.agent_session_id
      return unless id.to_s.match?(/\A[\w-]+\z/) && answer.turn_token.to_s.match?(/\A[0-9a-f-]{36}\z/)
      AuditImport.call(answer, File.join(@directory, "agent", "sessions", id, "audit-#{answer.turn_token}.jsonl"))
    end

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
        raise AgentError, "Укажите Docker-образ для Bash" if policy["docker_image"].blank?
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
      argv.concat(["-p", "-"])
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
          raise AgentError, "Проверьте подключение основной модели в Rails credentials."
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
      env["FREE_AGENT_AUDIT_TURN"] = turn if turn
      input, output, process = Open3.popen2(env, *argv, chdir: work, pgroup: true, unsetenv_others: true, err: File::NULL)
      begin
        Timeout.timeout(cfg.timeout) do
          if interaction
            input.puts(JSON.generate(prompt))
            input.flush
          else
            input.write(prompt)
            input.close
          end
          output.each_line do |line|
            event = JSON.parse(line)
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
          raise AgentError, "Агент не смог завершить ответ. Проверьте подключение к модели." unless process.value.success? && (result.is_a?(String) || result.is_a?(PendingQuestion))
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
    rescue Timeout::Error
      raise AgentError, "Истекло время ожидания агента"
    rescue JSON::ParserError, KeyError, SystemCallError => e
      raise AgentError, "Ошибка соединения с CLI (#{e.class})"
    end
  end
end
