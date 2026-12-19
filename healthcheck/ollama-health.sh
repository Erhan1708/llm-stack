#!/usr/bin/env bash
# Healthcheck готовности Ollama: проверяет не только живость процесса, но и то, что модель
# реально генерирует токен. curl в образе нет, поэтому HTTP идёт через bash /dev/tcp.
#
# Коды результата:
#   OK        — API отвечает, модель есть, сгенерирован 1 токен; счётчик сбоев обнуляется
#   NOT READY — модель ещё скачивается, сервер занят (503) или контейнер только стартовал;
#               статус unhealthy, но сбоем не считается
#   UNHEALTHY — API молчит, отвечает ошибкой или генерация зависла; считается сбоем.
#               После HEALTH_MAX_FAILS сбоев подряд убивает процессы контейнера (SIGKILL):
#               tini завершается, и restart policy поднимает контейнер заново.
#               Сам Docker unhealthy-контейнеры не перезапускает.
set -u
export LC_ALL=C

MODEL="${HEALTH_MODEL:?HEALTH_MODEL не задан}"
[[ $MODEL == *:* ]] || MODEL="$MODEL:latest"
ADDR="${HEALTH_ADDR:-127.0.0.1}"
PORT="${HEALTH_PORT:-11434}"
MAX_FAILS="${HEALTH_MAX_FAILS:-3}"
GRACE="${HEALTH_GRACE:-120}"          # секунды после старта, когда сбои не ведут к рестарту
GEN_TIMEOUT="${HEALTH_GEN_TIMEOUT:-45}"
STATE="${HEALTH_STATE:-/tmp/ollama-health.fails}"

# http METHOD PATH TIMEOUT [BODY] -> печатает сырой HTTP-ответ
http() {
  local method=$1 path=$2 tmo=$3 body=${4:-}
  { exec 3<>"/dev/tcp/$ADDR/$PORT"; } 2>/dev/null || return 1
  printf '%s %s HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s' \
    "$method" "$path" "${#body}" "$body" >&3
  timeout "$tmo" cat <&3
  local rc=$?
  exec 3>&-
  return $rc
}

container_age() {
  local st up
  read -r -a st < /proc/1/stat
  read -r up _ < /proc/uptime
  echo $(( ${up%.*} - ${st[21]} / $(getconf CLK_TCK) ))
}

ok()       { echo 0 > "$STATE"; echo "OK: $*"; exit 0; }
notready() { echo "NOT READY: $*"; exit 1; }
fail() {
  local age n
  age=$(container_age)
  if (( age < GRACE )); then notready "(grace ${age}s/${GRACE}s) $*"; fi
  n=$(( $(cat "$STATE" 2>/dev/null || echo 0) + 1 ))
  echo "$n" > "$STATE"
  echo "UNHEALTHY ($n/$MAX_FAILS): $*"
  if (( n >= MAX_FAILS )); then
    echo 0 > "$STATE"
    echo "лимит сбоев исчерпан, перезапускаю контейнер"
    # SIGKILL всем процессам контейнера, кроме PID 1 и себя: зависший или остановленный
    # ollama serve на SIGTERM не отреагирует. После смерти дочернего процесса tini
    # завершается, и restart policy поднимает контейнер заново.
    kill -KILL -1
  fi
  exit 1
}
status_of() { local r=$1; echo "${r:9:3}"; }

# 1. Процесс жив и HTTP отвечает
resp=$(http GET /api/version 5) || fail "API не отвечает на /api/version"
[[ $(status_of "$resp") == 200 ]] || fail "/api/version вернул $(status_of "$resp")"

# 2. Модель лежит в volume
resp=$(http GET /api/tags 5) || fail "API не отвечает на /api/tags"
[[ $resp == *"\"name\":\"$MODEL\""* ]] || notready "модели $MODEL ещё нет, идёт загрузка (model-init)"

# 3. Модель реально генерирует токен
body="{\"model\":\"$MODEL\",\"prompt\":\"ping\",\"stream\":false,\"options\":{\"num_predict\":1,\"temperature\":0}}"
resp=$(http POST /api/generate "$GEN_TIMEOUT" "$body") || fail "генерация не уложилась в ${GEN_TIMEOUT}s"
code=$(status_of "$resp")
case $code in
  200) [[ $resp == *'"done":true'* ]] && ok "$MODEL сгенерировала токен" || fail "ответ без done:true" ;;
  503) notready "сервер занят, очередь полна (503)" ;;
  *)   fail "/api/generate вернул $code: ${resp#*$'\r\n\r\n'}" ;;
esac
