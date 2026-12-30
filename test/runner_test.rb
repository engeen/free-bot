require "minitest/autorun"
require "tmpdir"
require "stringio"
require "rbconfig"
require "free_bot"
require "free_bot/runner"

I18n.load_path.concat(Dir[File.expand_path("../config/locales/*.yml", __dir__)])

class RunnerTest < Minitest::Test
  Conversation = Struct.new(:token, :agent_session_id, :agent_settings, :credential_profile) do
    def update!(agent_session_id:)
      self.agent_session_id = agent_session_id
    end
  end

  def setup
    @dir = Dir.mktmpdir
    @settings = FreeBot.config
    @before = [@settings.data_root, @settings.executable, @settings.timeout, @settings.gateway_turn_timeout]
    @settings.data_root = @dir
    @settings.executable = File.join(@dir, "cli")
    @conversation = Conversation.new(SecureRandom.uuid)
    @runner = FreeBot::Runner.new(@conversation)
  end

  def teardown
    @settings.data_root, @settings.executable, @settings.timeout, @settings.gateway_turn_timeout = @before
    FileUtils.remove_entry(@dir)
  end

  def cli(code)
    File.write(@settings.executable, "#!#{RbConfig.ruby}\nrequire 'json'\n" + code)
    File.chmod(0o700, @settings.executable)
  end

  def test_stream_escapes_newlines_and_preserves_cli_session
    cli(<<~'CODE')
      abort unless ARGV.last(2) == ["-p", "-"] && STDIN.read == "hello"
      puts JSON.generate(type: "session", id: "agent-id")
      puts JSON.generate(type: "delta", text: "line\nline")
      puts JSON.generate(type: "result", text: "done")
    CODE
    io = StringIO.new
    @runner.synchronize do
      assert_raises(FreeBot::Busy) { FreeBot::Runner.new(@conversation).synchronize {} }
      assert_equal "done", @runner.call("hello") { |t, d| FreeBot::SSE.write(io, t, d) }
    end
    assert_equal "agent-id", @conversation.agent_session_id
    assert_equal "event: delta\ndata: {\"text\":\"line\\nline\"}\n\n", io.string
  end

  def test_child_process_uses_only_its_conversation_home_and_provider_key
    old_key = ENV["OPENAI_API_KEY"]
    old_resolver = @settings.credential_resolver
    ENV["OPENAI_API_KEY"] = "ambient-test-key"
    cli(<<~'CODE')
      abort if ENV.key?("OPENAI_API_KEY")
      abort unless ENV["FREE_AGENT_HOME"] == File.join(ENV.fetch("HOME"), "agent")
      puts JSON.generate(type: "result", text: ENV.fetch("FREE_BOT_PROVIDER_KEY", "anonymous"))
    CODE
    assert_equal "anonymous", @runner.call("hello")
    @settings.credential_resolver = ->(name, _) { {"api_key" => "test-#{name}"} }
    conversations = %w[alpha beta].map do |name|
      Conversation.new(SecureRandom.uuid, nil, {"provider" => "openai-chat", "api_base" => "https://example.test", "model" => name}, name)
    end
    replies = conversations.map { |chat| Thread.new { FreeBot::Runner.new(chat).call("hello") } }
    assert_equal %w[test-alpha test-beta], replies.map(&:value)
  ensure
    ENV["OPENAI_API_KEY"] = old_key
    @settings.credential_resolver = old_resolver
  end

  def test_streams_public_steps_without_tool_output
    cli(<<~'CODE')
      puts JSON.generate(type: "model_call", turn: 1)
      puts JSON.generate(type: "tool_start", description: "Проверяю ленту", command: "private")
      puts JSON.generate(type: "tool_end", result: "bash: blocked by hook: private")
      puts JSON.generate(type: "tool_end", result: "private")
      puts JSON.generate(type: "result", text: "done")
    CODE
    events = []
    @runner.call("hello") { |kind, data| events << [kind, data] }
    assert_equal %w[status action status status], events.map { |_, data| data.fetch(:kind) }
    assert_equal ["Contacting the model", "Проверяю ленту", "Tool call blocked", "Tool call completed"],
      events.map { |_, data| data.fetch(:text) }
  end

  def test_invalid_protocol_and_missing_result_release_lock
    ["puts 'not-json'", "exit 0", "exit 3"].each do |code|
      cli(code)
      assert_raises(FreeBot::AgentError) { @runner.synchronize { @runner.call("hello") } }
    end
    @runner.synchronize { assert true }
  end
end

class RunnerTest
  def test_quota_messages_distinguish_ledger_and_provider
    quota = {"scope" => "project", "key" => "cost_usd_monthly", "used" => 0.78257769,
      "limit" => 1, "requested" => 0.39662, "reset_at" => Time.utc(2027, 1, 1).to_i}
    text = FreeBot::AgentError.localized("gateway_quota_exceeded", quota: quota).message
    assert_includes text, "project’s monthly budget is $1.00"
    assert_includes text, "$0.78257769"
    assert_includes text, "$0.39662"
    assert_includes text, "2027-01-01 00:00 UTC"
    assert_includes FreeBot::AgentError.localized("gateway_quota_exceeded", quota: {"scope" => "provider"}).message, "provider reported"
    assert_includes FreeBot::AgentError.localized("gateway_quota_exceeded").message, "Quota exhausted"
  end

  def test_gateway_events_propagate_wait_and_terminal_errors
    cli(<<~'CODE')
      STDIN.read
      puts JSON.generate(type: "gateway_waiting", seconds: 3)
      puts JSON.generate(type: "gateway_started")
      puts JSON.generate(type: "gateway_error", code: "rate_limited", seconds: 42)
    CODE
    progress = []
    error = assert_raises(FreeBot::AgentError) do
      @runner.call("hello") { |_, data| progress << data }
    end
    assert_equal %w[gateway_waiting gateway_started], progress.map { |data| data[:kind] }
    assert_equal 3, progress.first[:seconds]
    assert_includes error.message, "42"
  end

  def test_multiple_queue_waits_pause_active_timeout_without_resetting_it
    @settings.timeout = 1
    @settings.gateway_turn_timeout = 5
    @conversation.agent_settings = {"gateway" => {"queue" => {"max_wait_seconds" => 1}}}
    cli(<<~'CODE')
      $stdout.sync = true
      3.times do
        2.times do
          puts JSON.generate(type: "gateway_waiting", seconds: 1)
          sleep 0.36
        end
        puts JSON.generate(type: "gateway_started")
      end
      puts JSON.generate(type: "result", text: "done")
    CODE
    assert_equal "done", @runner.call("hello")
  end

  def test_gateway_wait_forever_still_has_a_turn_deadline
    @settings.timeout = 1.2
    @settings.gateway_turn_timeout = 1.8
    @conversation.agent_settings = {"gateway" => {"queue" => {"mode" => "wait_forever"}}}
    cli(<<~'CODE')
      $stdout.sync = true
      puts JSON.generate(type: "gateway_waiting", seconds: 60)
      sleep 4
      puts JSON.generate(type: "result", text: "late")
    CODE
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    error = assert_raises(FreeBot::AgentError) { @runner.call("hello") }
    assert_includes error.message, "timed out"
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :>=, 1.75
  end

  def test_turn_specific_timeouts_override_global_defaults
    original = @settings.session_resolver
    route = {"provider" => "openai-chat", "api_base" => "https://example.test"}
    settings = route.merge("model" => "test", "connection" => "test", "system_prompt" => "")
    runtime = {settings: settings, connections: {"test" => route}, timeout: 0.7, gateway_turn_timeout: 1.3}
    @settings.session_resolver = ->(_) { runtime }
    cli(<<~'CODE')
      $stdout.sync = true
      puts JSON.generate(type: "gateway_waiting", seconds: 10)
      sleep 3
      puts JSON.generate(type: "result", text: "late")
    CODE
    direct = assert_raises(FreeBot::AgentError) { @runner.call("hello") }
    assert_equal "the_agent_timed_out", direct.failure["key"]
    assert_equal 0.7, direct.failure.dig("args", "seconds")
    settings["gateway"] = {"enabled" => true}
    queued = assert_raises(FreeBot::AgentError) { @runner.call("hello") }
    assert_equal "turn_timed_out", queued.failure["key"]
    assert_equal 1.3, queued.failure.dig("args", "seconds")
    runtime[:gateway_turn_timeout] = runtime[:timeout]
    cli("sleep 3")
    equal_limits = assert_raises(FreeBot::AgentError) { @runner.call("hello") }
    assert_equal "turn_timed_out", equal_limits.failure["key"]
  ensure
    @settings.session_resolver = original
  end

  def test_active_time_accumulates_across_requests
    @settings.timeout = 0.8
    @settings.gateway_turn_timeout = 4
    @conversation.agent_settings = {"gateway" => {"enabled" => true}}
    cli(<<~'CODE')
      $stdout.sync = true
      sleep 0.45
      puts JSON.generate(type: "gateway_waiting", seconds: 1)
      sleep 0.2
      puts JSON.generate(type: "gateway_started")
      sleep 0.45
      puts JSON.generate(type: "result", text: "late")
    CODE
    assert_raises(FreeBot::AgentError) { @runner.call("hello") }
  end
end
