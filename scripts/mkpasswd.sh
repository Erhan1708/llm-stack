#!/usr/bin/env bash
# Добавляет или обновляет пользователя basic auth (хеш SHA-512 crypt).
#   ./scripts/mkpasswd.sh <user>
set -euo pipefail
cd "$(dirname "$0")/.."
user="${1:?usage: $0 <user>}"
read -rsp "Пароль для $user: " pass; echo
[[ ${#pass} -ge 12 ]] || { echo "нужно минимум 12 символов"; exit 1; }
hash=$(openssl passwd -6 -stdin <<<"$pass")
mkdir -p secrets; touch secrets/htpasswd
grep -v "^$user:" secrets/htpasswd > secrets/htpasswd.tmp || true
echo "$user:$hash" >> secrets/htpasswd.tmp
mv secrets/htpasswd.tmp secrets/htpasswd
chmod 644 secrets/htpasswd   # nginx читает файл от своего пользователя
echo "готово: secrets/htpasswd (после изменения: docker compose exec proxy nginx -s reload)"
