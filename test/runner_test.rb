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
    @before = [@settings.data_root, @settings.executable, @settings.timeout]
    @settings.data_root = @dir
    @settings.executable = File.join(@dir, "cli")
    @conversation = Conversation.new(SecureRandom.uuid)
    @runner = FreeBot::Runner.new(@conversation)
  end

  def teardown
    @settings.data_root, @settings.executable, @settings.timeout = @before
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
