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
bin/rails active_storage:install
bin/rails db:migrate
```

Генератор создаёт initializer и таблицы `free_bot_conversations`, `free_bot_messages`. К моменту миграции таблица выбранного класса пользователя должна существовать. Для нестандартного имени таблицы или UUID-ключа скорректируйте внешний ключ в сгенерированной миграции.

## Ruby API

```ruby
FreeBot.configure do |bot|
  bot.user_class = "User"
  bot.executable = "/absolute/path/to/free-agent/bin/free-agent"
  bot.agent_config = { "provider" => "openai-responses", "model" => "gpt-6.1-sol", "api_base" => "https://api.openai.com/v1" }
  bot.credential_resolver = ->(name, settings) { ChatProfile.credentials_for(name, settings) } # free-chat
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

Блок опционален. `ask!` синхронно возвращает сохранённое сообщение ассистента. `progress` передаёт описание текущего шага в поле `text`, `delta` несёт очередную часть текста, `done` — полный ответ и ID сообщения. Ошибки процесса представлены классом `FreeBot::AgentError`, параллельная отправка в тот же диалог — `FreeBot::Busy`. Приложение само авторизует пользователя, выставляет заголовок `text/event-stream` и закрывает поток. Реализация контроллера есть в соседнем проекте free-chat.

CLI получает запрос через stdin (`--json -p -`), при следующих сообщениях получает `--resume ID`. Для веб-диалогов Bash по умолчанию включён в Docker; профиль может отключить его параметром `bash_enabled`. Подключение и ключ передаёт хост через `bot.credential_resolver`. Для дочернего CLI движок задаёт отдельные `HOME` и `FREE_AGENT_HOME` внутри каталога диалога. Состояние и блокировки лежат в `bot.data_root` (по умолчанию `storage/free_bot`), отдельный каталог на диалог. Все процессы приложения должны использовать одни БД и каталог состояния с поддержкой flock.

## Проверка

```sh
bundle install
bundle exec ruby -Ilib test/runner_test.rb
gem build free_bot.gemspec
```

При создании диалога можно передать `settings:` (параметры CLI) и `credential_profile:` (имя подключения). Приложение может задать `bot.credential_resolver` как callable с аргументами `profile, settings`, возвращающий hash с ключом `"api_key"` и опциональным `"login"`. В этом режиме задайте протокол `provider` и адрес `api_base` и храните секреты в credentials хоста. Пример реализации есть в free-chat.

`chat.agent_session_id` сохраняется из события CLI и используется для продолжения диалога. `answer.api_requests` возвращает попытки HTTP с запросом, ответом, длительностью, статусом и расходом. `answer.actions` содержит наблюдаемые действия. `usage_by_model` на обеих репликах описывает расход одного хода. Для итога по диалогу суммируйте только сообщения ассистента. Журнал сохраняется при импорте. Повторный вызов `FreeBot::Runner.new(chat).import(answer)` обновляет существующие записи.


Для передачи нескольких подключений задайте `bot.connections_resolver` и `bot.model_catalog_resolver`. Первый возвращает именованные протоколы, адреса и авторизации, второй — доступные модели со ссылками на подключения. Runner передаёт авторизации процессу CLI в памяти и обновляет каталог при каждом запуске. Рабочие настройки и метрики диалога хранят только имена подключений.

Генератор установки добавляет `docker/free_bot/Dockerfile` в приложение. Команда `bin/rails free_bot:sandbox:build` собирает образ `free-bot-sandbox:local`; тег по умолчанию задаётся в `bot.docker_image`. Хост может запретить Bash глобально параметром `bot.allow_shell = false`. Профиль диалога может отключить Bash или выбрать другой Docker-образ.

Метод `chat.ask!(text, images: uploads, files: documents)` принимает до пяти файлов суммарно, по 5 МБ каждый. Поддерживаются JPEG, PNG, WebP, GIF, PDF и текстовые документы. Полученные от CLI файлы прикрепляются к ответу ассистента. Они прикрепляются к сообщению пользователя через Active Storage. Настройте сервис Active Storage в приложении. Текст при наличии вложений можно оставить пустым. Для передачи изображений требуется CLI с поддержкой `--prompt-json`.

При `ask_user` метод `ask!` возвращает сообщение со статусом `awaiting_user`. Вопрос и варианты лежат в `message.question_data`. Продолжить ту же сессию можно через `chat.ask!("Свой ответ", answer_to: message.id)`. Ход освобождает блокировку на время ожидания. Пока агент работает, `chat.clarify!("Уточнение", turn: turn_token)` ставит текст в очередь текущего хода. Токен приходит в событии `started`. После закрытия очереди метод поднимает `FreeBot::Busy`.
