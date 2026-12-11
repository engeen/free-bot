require "fileutils"
require "json"
require "open3"
require_relative "audit_import"
require_relative "progress"
require "timeout"

module FreeBot
  class Runner
    def initialize(conversation)
      @conversation = conversation
      root = FreeBot.config.data_root || Rails.root.join("storage/free_bot")
      @directory = File.join(root.to_s, conversation.token)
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

    def call(prompt, turn: nil)
      cfg = FreeBot.config
      home = File.join(@directory, "agent")
      work = File.join(@directory, "work")
      FileUtils.mkdir_p([home, work], mode: 0o700)
      # Browser accounts share an OS account. Veto model shell calls before Bash spawns.
      policy = (@conversation.agent_settings || cfg.agent_config).stringify_keys.merge("snapshots" => false)
      unless cfg.allow_shell
        policy["hooks"] = { "pre_bash" => "echo 'Shell commands are disabled for web conversations' >&2; exit 1" }
      end
      File.write(File.join(home, "config.json"), JSON.generate(policy), perm: 0o600)
      auth = File.join(home, "auth.json")
      if !cfg.credential_resolver && cfg.credentials_file && File.file?(cfg.credentials_file)
        FileUtils.copy_file(cfg.credentials_file, auth)
        File.chmod(0o600, auth)
      elsif File.exist?(auth)
        File.unlink(auth)
      end
      argv = [cfg.executable.to_s, "--json"]
      argv.concat(["--resume", @conversation.agent_session_id]) if @conversation.agent_session_id.present?
      argv.concat(["-p", "-"])
      env = (defined?(Bundler) ? Bundler.unbundled_env : ENV.to_h).merge("FREE_AGENT_HOME" => home, "FREE_AGENT_RUBY" => RbConfig.ruby)
      result = nil
      if cfg.credential_resolver
        env = env.slice("PATH", "HOME", "LANG", "LC_ALL", "TMPDIR", "SSL_CERT_FILE", "SSL_CERT_DIR", "FREE_AGENT_HOME", "FREE_AGENT_RUBY")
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
          input.write(prompt)
          input.close
          output.each_line do |line|
            event = JSON.parse(line)
            case event.fetch("type")
            when "session" then @conversation.update!(agent_session_id: event.fetch("id"))
            when "delta" then yield(:delta, { text: event.fetch("text") }) if block_given?
            when "result" then result = event.fetch("text")
            else
              label = Progress.label(event["type"], event)
              yield(:progress, { text: label }) if label && block_given?
            end
          end
          raise AgentError, "Агент не смог завершить ответ. Проверьте подключение к модели." unless process.value.success? && result.is_a?(String)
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
