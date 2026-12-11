# free-bot

Rails Engine для общения с `free-agent` через Ruby. Движок добавляет модели, генератор миграции и SSE-кодировщик. Веб-маршруты и представления принадлежат приложению.

## Установка

Для соседних репозиториев добавьте в Gemfile приложения:

```ruby
gem "free_bot", path: "../free-bot"
```

```sh
bundle install
bin/rails generate free_bot:install --user-class=User
bin/rails db:migrate
```

Генератор создаёт initializer и таблицы `free_bot_conversations`, `free_bot_messages`. К моменту миграции таблица выбранного класса пользователя должна существовать. Для нестандартного имени таблицы или UUID-ключа скорректируйте внешний ключ в сгенерированной миграции.

## Ruby API

```ruby
FreeBot.configure do |bot|
  bot.user_class = "User"
  bot.executable = "/absolute/path/to/free-agent/bin/free-agent"
  bot.agent_config = { "provider" => "openai-responses", "model" => ENV.fetch("BOT_MODEL") }
  bot.timeout = 180
end

chat = FreeBot.start!(user: current_user)
chat = FreeBot.for(current_user).find(chat.id)
answer = chat.ask!("Помоги составить план") do |event, payload|
  FreeBot::SSE.write(response.stream, event, payload)
end
answer.content
chat.messages.pluck(:role, :content, :status)
```

Блок опционален. `ask!` синхронно возвращает сохранённое сообщение ассистента. `delta` несёт очередную часть текста, `done` — полный ответ и ID сообщения. Ошибки процесса представлены классом `FreeBot::AgentError`, параллельная отправка в тот же диалог — `FreeBot::Busy`. Приложение само авторизует пользователя, выставляет заголовок `text/event-stream` и закрывает поток. Реализация контроллера есть в соседнем проекте free-chat.

CLI получает запрос через stdin (`--json -p -`), при следующих сообщениях получает `--resume ID`. Для веб-диалогов по умолчанию движок блокирует вызовы Bash пользовательским хуком. Для хоста, запускающего CLI в изолированной среде, доступна настройка `bot.allow_shell = true`. Ключ можно передать через переменную окружения провайдера или `bot.credentials_file` в формате auth.json агента. Состояние и блокировки лежат в `bot.data_root` (по умолчанию `storage/free_bot`), отдельный каталог на диалог. Все процессы приложения должны использовать одни БД и каталог состояния с поддержкой flock.

## Проверка

```sh
bundle install
bundle exec ruby -Ilib test/runner_test.rb
gem build free_bot.gemspec
```
