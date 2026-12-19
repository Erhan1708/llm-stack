#!/usr/bin/env bash
# Проверка восстановления: убиваем процессы инференса и смотрим, как стек поднимается сам.
#   LLM_USER=... LLM_PASS=... ./scripts/chaos-test.sh
# Если Docker требует sudo: DOCKER="sudo docker" ./scripts/chaos-test.sh
set -euo pipefail
cd "$(dirname "$0")/.."
set -a; source .env; set +a

DC="${DOCKER:-docker} compose"
URL="http://127.0.0.1:${PROXY_PORT:-8080}"
AUTH="${LLM_USER:?задайте LLM_USER}:${LLM_PASS:?задайте LLM_PASS}"
START_TS=$(date +%s)

say()    { printf '\n\033[1;36m== %s\033[0m\n' "$*"; }
health() { ${DOCKER:-docker} inspect -f '{{.State.Health.Status}}' "$($DC ps -q ollama)" 2>/dev/null || echo none; }
wait_healthy() {
  local t0=$SECONDS
  until [[ $(health) == healthy ]]; do
    (( SECONDS - t0 > ${1:-900} )) && { echo "не дождался healthy"; exit 1; }
    sleep 2
  done
  echo "ollama healthy через $((SECONDS - t0)) с"
}
stream() {  # [prompt] -> печатает: http_code ttfb total и чем закончился стрим
  local out prompt=${1:-Посчитай от 1 до 30}; out=$(mktemp)
  curl -sS -o "$out" -u "$AUTH" -m 120 \
    -w '%{http_code} ttfb=%{time_starttransfer}s total=%{time_total}s' \
    "$URL/api/generate" -d "{\"model\":\"$MODEL\",\"prompt\":\"$prompt\",\"stream\":true}" || true
  printf '  chunks=%s end=%s\n' "$(wc -l < "$out")" \
    "$(tail -n1 "$out" | jq -c 'if .error then {error} elif .done then "done:true" else "ОБОРВАН" end' 2>/dev/null || echo ОБОРВАН)"
  rm -f "$out"
}
# kill -9 процессу инференса внутри контейнера:
#   serve  — /bin/ollama serve
#   runner — процесс модели: llama-server (Ollama >= 0.40) или "ollama runner" (старые версии)
kill_proc() {
  $DC exec -T ollama bash -c '
    for p in /proc/[0-9]*; do
      mapfile -d "" -t a < "$p/cmdline" 2>/dev/null || continue
      exe=${a[0]:-}; arg=${a[1]:-}
      case '"$1"' in
        serve)  [[ $exe == *ollama && $arg == serve ]] ;;
        runner) [[ $exe == *llama-server || ($exe == *ollama && $arg == runner) ]] ;;
      esac || continue
      echo "kill -9 ${p#/proc/} (${exe##*/} ${arg})"; kill -9 "${p#/proc/}"
    done; true'
}

say "0. Ждём готовности"
wait_healthy

say "1. Базовый запрос (тёплая модель)"
stream

say "2. Убиваем runner (процесс модели) посреди стрима"
stream "Напиши подробный рассказ на 500 слов о море" & sleep 1
kill_proc runner
wait
echo "следующий запрос: ollama serve сама поднимает runner"
stream

say "3. Убиваем сам ollama serve (kill -9), контейнер должен перезапуститься"
restarts_before=$(${DOCKER:-docker} inspect -f '{{.RestartCount}}' "$($DC ps -q ollama)")
kill_proc serve
t0=$SECONDS
while :; do
  r=$(curl -s -o /dev/null -u "$AUTH" -m 30 -w '%{http_code}' "$URL/api/generate" \
      -d "{\"model\":\"$MODEL\",\"prompt\":\"ok\",\"stream\":false,\"options\":{\"num_predict\":1}}" || echo 000)
  echo "  t+$((SECONDS - t0))s -> HTTP $r"
  [[ $r == 200 ]] && break
  (( SECONDS - t0 > 300 )) && { echo "не восстановился за 300 с"; exit 1; }
  sleep 1
done
echo "API снова отвечает через $((SECONDS - t0)) с"
wait_healthy
echo "RestartCount: $restarts_before -> $(${DOCKER:-docker} inspect -f '{{.RestartCount}}' "$($DC ps -q ollama)")"

say "4. Тёплый запрос после восстановления"
stream

say "5. Логи прокси за время теста (status / upstream / ttft)"
$DC logs --no-log-prefix --since "$START_TS" proxy 2>/dev/null \
  | grep '^{' \
  | jq -r '[.ts[11:19], .status, ("up="+.upstream_status), ("ttft="+.ttft_s), ("total="+(.request_s|tostring)), .uri] | @tsv'
