# llm-stack: Ollama + nginx с healthcheck, лимитами и авторизацией

```
клиент ──basic auth──▶ nginx :8080 (127.0.0.1) ──▶ ollama :11434 (только внутренняя сеть)
                       rate limit, таймауты под stream,     healthcheck: API + модель реально
                       JSON-логи с ttft и статусами         генерирует 1 токен
```

| Требование | Где сделано |
|---|---|
| Лимиты ресурсов | `mem_limit`/`memswap_limit` (без swap), `cpus`, `pids_limit`, `OLLAMA_MAX_QUEUE`, `NUM_PARALLEL`, `limit_conn` |
| Restart policy | `restart: unless-stopped`; `init: true`: если `ollama serve` упадёт, контейнер завершится и Docker его перезапустит |
| Раздельные volumes | `ollama-models` (модели); конфиг и пароли подключены отдельно, read-only; у nginx rootfs read-only + tmpfs |
| Диск | ротация логов (5 × 20 МБ на сервис), `/api/pull,create,delete,push,copy,blobs` закрыты прокси (403) |
| Кастомный healthcheck | `healthcheck/ollama-health.sh`: `/api/version`, затем модель в `/api/tags`, затем `generate` на 1 токен. После 3 реальных сбоев подряд перезапускает контейнер (сам Docker unhealthy-контейнеры не рестартует) |
| Прокси | `nginx/nginx.conf`: `proxy_buffering off`, `read_timeout 300s`, `connect_timeout 5s`, 30 запросов в минуту на генерацию, 4 стрима на IP, basic auth, ошибки отдаются как JSON 503/429 |
| Логи | JSON: `status`, `upstream_status`, `ttft_s` (время до первого токена), `request_s`, `limit_req` |

## Запуск

```bash
cp .env.example .env                # при необходимости поправить MODEL и лимиты
./scripts/mkpasswd.sh admin         # пароль для basic auth
sudo docker compose up -d           # или добавить себя в группу docker
sudo docker compose ps              # ollama станет healthy после загрузки модели

curl -N -u admin:ПАРОЛЬ http://127.0.0.1:8080/api/generate \
  -d '{"model":"qwen2.5:0.5b","prompt":"Привет"}'
# OpenAI-совместимый API: http://127.0.0.1:8080/v1/chat/completions
```

GPU NVIDIA (нужны драйвер и nvidia-container-toolkit):
`sudo docker compose -f compose.yaml -f compose.gpu.yaml up -d`

## Проверка восстановления

```bash
DOCKER="sudo docker" LLM_USER=admin LLM_PASS=... ./scripts/chaos-test.sh
```
Что делает скрипт: (1) базовый стрим; (2) `kill -9` runner посреди генерации, затем следующий запрос
снова работает; (3) `kill -9` самого `ollama serve`: каждую секунду шлёт запрос и
показывает 503, пока сервис лежит, потом 200 и время восстановления, RestartCount растёт;
(4) выводит логи прокси со статусами и `ttft`.

Логи вручную: `sudo docker compose logs -f proxy | jq .`

## Удаление
`sudo docker compose down -v` удаляет контейнеры вместе с volume моделей.
