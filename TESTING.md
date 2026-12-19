# Проверка всех сценариев

Ручная проверка стека. Команды выполняются в обычном терминале из папки стека.

## 0. Подготовка

```bash
cd ~/Documents/llm-stack
newgrp docker          # только если ещё не перелогинивались после добавления в группу docker
set -a; . secrets/credentials.env; set +a
U=http://127.0.0.1:8080; A="$LLM_USER:$LLM_PASS"; M=qwen2.5:0.5b
```

Во втором окне терминала держите открытыми логи прокси. В них видны статус каждого запроса и `ttft` (время до первого токена):

```bash
cd ~/Documents/llm-stack && docker compose logs -f --no-log-prefix proxy | grep --line-buffered '^{' | jq -c '{status, upstream_status, ttft_s, request_s, uri}'
```

## 1. Запуск и готовность

```bash
docker compose up -d
docker compose ps
```

**Ожидается:** `ollama` и `proxy` в состоянии `(healthy)`, `model-init` в `Exited (0)`.

Последние результаты healthcheck:

```bash
docker inspect -f '{{range .State.Health.Log}}{{.Output}}{{end}}' llm-stack-ollama-1
```

**Ожидается:** `OK: qwen2.5:0.5b сгенерировала токен`. Если стек запускается впервые, сначала будет `NOT READY: модели ... ещё нет` — это нормально, идёт загрузка модели.

## 2. Авторизация

```bash
curl -s -o /dev/null -w '%{http_code}\n' $U/healthz                    # 200
curl -s -o /dev/null -w '%{http_code}\n' $U/api/tags                   # 401
curl -s -o /dev/null -w '%{http_code}\n' -u admin:wrong $U/api/tags    # 401
curl -s -o /dev/null -w '%{http_code}\n' -u $A $U/api/tags             # 200
```

## 3. Защита диска

```bash
curl -s -w ' %{http_code}\n' -u $A $U/api/pull -d '{"model":"llama3"}'
curl -s -w ' %{http_code}\n' -u $A -X DELETE $U/api/delete -d "{\"model\":\"$M\"}"
```

**Ожидается:** `403` и `{"error":"endpoint disabled by proxy"}`.

## 4. Стриминг

```bash
curl -N -u $A $U/api/generate -d "{\"model\":\"$M\",\"prompt\":\"Расскажи о море\"}"
```

**Ожидается:** строки JSON появляются по одной, пока модель пишет, а не одним куском в конце. Последняя строка содержит `"done":true`.

OpenAI-совместимый API:

```bash
curl -s -u $A $U/v1/chat/completions -d "{\"model\":\"$M\",\"messages\":[{\"role\":\"user\",\"content\":\"Привет\"}]}" | jq .choices[0].message.content
```

## 5. Rate limit

```bash
for i in $(seq 15); do curl -s -o /dev/null -w '%{http_code} ' -u $A $U/api/generate -d "{\"model\":\"$M\",\"prompt\":\"1\",\"stream\":false,\"options\":{\"num_predict\":1}}"; done; echo
```

**Ожидается:** около 10 ответов `200`, затем `429` с заголовком `Retry-After`. Если до этого вы недавно слали запросы, `200` будет меньше. Лимит восстанавливается за ~20 секунд, подождите их перед следующим шагом.

## 6. Падение процесса модели посреди ответа

В первом окне запустите длинный ответ:

```bash
curl -N -u $A $U/api/generate -d "{\"model\":\"$M\",\"prompt\":\"Напиши рассказ на 500 слов\"}"
```

Пока текст идёт, в другом окне убейте процесс модели:

```bash
docker exec llm-stack-ollama-1 pkill -9 llama-server
```

**Ожидается:** стрим обрывается последней строкой `{"error":"...unexpected EOF"}`. Повторите запрос: он сразу отвечает, а `ttft` в логе около 0.6 с, потому что модель загружается заново.

## 7. Падение основного процесса Ollama

```bash
docker inspect -f 'restarts={{.RestartCount}}' llm-stack-ollama-1
docker exec llm-stack-ollama-1 pkill -9 -f '^/bin/ollama serve'
for i in $(seq 8); do curl -s -o /dev/null -w "t+${i}s %{http_code}\n" -u $A $U/api/generate -d "{\"model\":\"$M\",\"prompt\":\"ok\",\"stream\":false,\"options\":{\"num_predict\":1}}"; sleep 1; done
docker inspect -f 'restarts={{.RestartCount}}' llm-stack-ollama-1
```

**Ожидается:**
- первые 1–2 запроса получают `503`, дальше идут `200`;
- `restarts` вырос на 1;
- в логе прокси видна строка `status 503, upstream_status 502`.

## 8. Зависание (процесс жив, но не отвечает)

```bash
docker exec llm-stack-ollama-1 pkill -STOP -f '^/bin/ollama serve'
watch -n 10 "docker inspect -f '{{.State.Health.Status}} restarts={{.RestartCount}}' llm-stack-ollama-1; docker inspect -f '{{range .State.Health.Log}}{{.Output}}{{end}}' llm-stack-ollama-1 | tail -2"
```

**Ожидается:**
- если контейнер запущен меньше 2 минут назад, сначала идёт `NOT READY: (grace ...)`;
- затем `UNHEALTHY (1/3)` → `(2/3)` → `(3/3)`;
- после этого контейнер перезапускается сам: `restarts` растёт, статус снова `healthy`.

Обычно на это уходит около 1,5 минуты, после свежего старта до 3 минут. Выход из `watch`: Ctrl+C.

## 9. Всё сразу автоматически

Сценарии 1, 6, 7 и логи прокси проверяет один скрипт:

```bash
./scripts/chaos-test.sh
```

**Ожидается:**
- на шаге 2 `kill -9 ... (llama-server)` и `end={"error":...}`;
- на шаге 3 `503`, затем `200` и рост `RestartCount`;
- в конце таблица логов прокси.

Сценарий зависания (8) скрипт не проверяет, только вручную.

## 10. Остановка

```bash
docker compose down        # остановить, модель останется
docker compose down -v     # остановить и удалить модель
```

Пока стек запущен, он держит модель в памяти и нагружает процессор: healthcheck раз в 30 с генерирует токен. Когда закончите проверку, остановите его командой `docker compose down`.
