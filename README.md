# FreeBot

FreeBot is a Rails engine for building conversations backed by the [free-agent CLI](https://github.com/engeen/free-agent). It ties each conversation to one of your application's users, persists messages in Active Record, and resumes the agent's session on the next turn. Your application owns authentication, routes, controllers, and views. The engine exposes a Ruby API and a Server-Sent Events (SSE) encoder.

```ruby
chat = FreeBot.start!(user: current_user, title: "Release notes")
reply = chat.ask!("Draft release notes from these changes: added CSV export and fixed login.")
reply.content
```

## Background & Motivation

Inspired by Microsoft Research's [FreeHand](https://github.com/microsoft/FreeHand), this project explores how far frontier models can go with a minimal agent harness, sandboxed execution, and the freedom to choose their own approach to solving tasks.

I wrote about the design philosophy, architecture, practical experiments, and how to build a fully functional AI chatbot with Ruby on Rails in about 30 minutes:

📝 [How to Build a Powerful AI Chatbot in 30 Minutes with Ruby on Rails](https://medium.com/@yurynovikov/how-to-build-a-powerful-ai-chatbot-in-30-minutes-with-ruby-on-rails-fafdd9ee4d41)

🚀 [Try the live demo](https://chat.pubbup.net/)

## Installation

Use a Rails 8 application with Active Storage and an existing user model. Install the free-agent CLI on the machine running Rails and make its executable available on the application process's PATH, or configure its absolute path below.

Add the engine to your Gemfile:

```ruby
gem "free_bot", git: "https://github.com/engeen/free-bot.git"
```

Run the installer from the host application:

```sh
bundle install
bin/rails generate free_bot:install --user-class=User
bin/rails db:migrate
bin/rails free_bot:sandbox:build
```

If the application has not installed Active Storage yet, run `bin/rails active_storage:install` before migrating and configure its storage service. The FreeBot generator creates an initializer, migrations for conversations, messages, and API requests, and `docker/free_bot/Dockerfile`. For a UUID user key or a custom user table name, adjust the generated user reference before running the migrations.

`bot.timeout` defaults to 600 seconds of active CLI work. Gateway queue waits pause this timer. `bot.gateway_turn_timeout` caps the entire gateway turn at 900 seconds by default, including all waits. Direct turns use only the active limit. The session resolver may return `:timeout` and `:gateway_turn_timeout` in seconds alongside `:settings` to override these defaults per turn.

Use the install generator's `add_free_bot_failure` migration when upgrading an existing host. Failed assistant messages expose `failure_description`. Call `chat.resume_reply!(chat.resumable_answer.id, &listener)` when a resumable answer exists. This starts a new audit turn in the same session using `--resume-turn`.

The sandbox includes Python 3 as both `python` and `python3`. The build task uses Docker to build the default `free-bot-sandbox:local` image. With Bash enabled, commands run in a persistent session container with the working directory mounted at `/workspace`. Rails and provider requests run on the host. For a deployment without shell access, set `bot.allow_shell = false` and skip the image build.

## Configuration

Store provider credentials in the **host application's** encrypted Rails credentials. For example, add this entry with `bin/rails credentials:edit`:

```yaml
free_bot:
  openai_api_key: your-api-key
```

Configure the engine in `config/initializers/free_bot.rb`. Pick a model available to your provider account.

```ruby
FreeBot.configure do |bot|
  bot.user_class = "User"
  bot.executable = ENV.fetch("FREE_AGENT_EXECUTABLE", "free-agent")
  bot.agent_config = {
    "provider" => "openai-responses",
    "api_base" => "https://api.openai.com/v1",
    "model" => "gpt-6.1-sol"
  }

  bot.connections_resolver = lambda do
    {
      "default" => {
        "provider" => "openai-responses",
        "api_base" => "https://api.openai.com/v1",
        "api_key" => Rails.application.credentials.free_bot.fetch(:openai_api_key)
      }
    }
  end
end
```

The runner resolves credentials at launch and passes them to the CLI process. For multiple providers, return additional named connections and set `bot.model_catalog_resolver` to a callable returning the profiles available to the agent's `ask_model` tool. Each profile identifies its `connection`, `provider`, `api_base`, and `model`. To choose the primary connection per conversation, pass `credential_profile:` and matching `settings:` to `FreeBot.start!`. Keep secrets in the resolver because conversation settings are persisted.

## Conversations and attachments

Look up conversations through the authenticated user's scope in each request. The same conversation ID resumes the same CLI session.

```ruby
chat = FreeBot.for(current_user).find(params[:conversation_id])
reply = chat.ask!("Summarize the attached documents.",
  files: Array(params[:files]), images: Array(params[:images]))

reply.content       # Assistant text
reply.files         # Generated documents in Active Storage
reply.images        # Generated images in Active Storage
chat.messages       # Ordered user and assistant messages
```

Pass Rails uploaded files. Each message accepts up to five uploads in total, up to 5 MiB each. Images can be JPEG, PNG, WebP, or GIF. Documents can be PDF or UTF-8 TXT, Markdown, CSV, or JSON. Generated PNGs and supported text artifacts emitted by the CLI are attached to the assistant message.

### Answering a question or steering a running turn

If the agent needs a decision, `ask!` returns a persisted assistant message with status `awaiting_user`. Render its question and choices. When the user submits an answer, use the pending message ID:

```ruby
chat = FreeBot.for(current_user).find(params[:conversation_id])
question = chat.messages.find(params[:question_id])
# question.content and question.question_data["choices"] are available to the UI.
reply = chat.ask!(params.require(:answer), answer_to: question.id)
```

A user can also clarify a task while the agent is working. From a separate request, call `chat.clarify!("Use the last 30 days", turn: turn_token)` with the token from the stream's `started` event. FreeBot queues the clarification for the running turn. Handle `FreeBot::Busy` if the turn has already closed or another request is trying to start a turn.

## Streaming from a Rails controller

The block passed to `ask!` receives events synchronously. For example, an application using Devise can expose a streaming action with its own nested route:

```ruby
# config/routes.rb
resources :conversations, only: [] do
  resources :replies, only: :create
end

# app/controllers/replies_controller.rb
class RepliesController < ApplicationController
  include ActionController::Live
  before_action :authenticate_user!

  def create
    chat = FreeBot.for(current_user).find(params[:conversation_id])
    prompt = params.require(:prompt)
    response.headers["Content-Type"] = "text/event-stream"
    response.headers["Cache-Control"] = "no-cache"
    chat.ask!(prompt) do |event, payload|
      FreeBot::SSE.write(response.stream, event, payload)
    end
  rescue FreeBot::Busy, FreeBot::AgentError => error
    FreeBot::SSE.write(response.stream, :error, { text: error.message })
  ensure
    response.stream.close
  end
end
```

Read the POST response as an SSE stream. Use `started` for the turn token, `progress` for activity labels, and `delta` for text chunks. The terminal event is either `done` (final text and message ID) or `awaiting_user` (question, choices, and message ID). Clients can use the message ID to retrieve attachments through an authorized application route.

## MCP, usage, and session storage

- **User-scoped tools.** Set `bot.mcp_resolver` to a callable taking a conversation and returning a hash keyed by server name. Each entry contains `endpoint`, `bearer_token`, and `description`. The host can issue a fresh token for `conversation.user` each time the CLI starts.
- **Usage and audit.** Inspect `reply.usage_by_model` for token counts, costs, and unknown-cost counts. Aggregate assistant messages when calculating conversation totals because both sides of a turn carry its usage. `reply.actions` records tool activity. Each entry in `reply.api_requests` represents one HTTP attempt and holds its endpoint, request, response, status, duration, and usage.
- **Storage.** The engine records the CLI session ID in `chat.agent_session_id`. Each conversation has a private CLI home and working directory under `storage/free_bot/<conversation-token>/` by default. Set `bot.data_root` to override the root. Processes serving the same conversations need a shared database and persistent filesystem with working `flock` support.

## Development

```sh
bundle install
bundle exec ruby -Ilib test/runner_test.rb
gem build free_bot.gemspec
```

For user-owned provider credentials, set `bot.session_resolver` to a callable that takes the conversation. It runs on every turn, including a resumed session. Return a hash with `:settings` (string keys for `provider`, `api_base`, `model`, `system_prompt`, `connection`, and `model_catalog`) and `:connections` (named credential records). Put API keys in `:connections` only. This resolver takes precedence over the shared connections and catalog resolvers. Raise `FreeBot::AgentError` to reject the turn when the owner has no credentials.

## License

FreeBot is licensed under the [MIT + No Capture License (MITNC-1.1)](LICENSE).
