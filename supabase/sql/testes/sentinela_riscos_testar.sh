#!/usr/bin/env bash
# Testa o sentinela num Postgres local e descartável. Não acessa a produção. Uso: bash supabase/sql/testes/sentinela_riscos_testar.sh
set -euo pipefail
aqui="$(cd "$(dirname "$0")" && pwd)"; bin="${PGBIN:-/usr/lib/postgresql/16/bin}"; dir="$(mktemp -d)"; porta="${PORTA:-54999}"
como=(); if [ "$(id -u)" = 0 ]; then como=(runuser -u postgres --); chown postgres "$dir"; fi
"${como[@]}" "$bin/initdb" -D "$dir/d" -U postgres -A trust -E UTF8 --locale=C.UTF-8 >/dev/null
"${como[@]}" "$bin/pg_ctl" -D "$dir/d" -o "-p $porta -k $dir -c listen_addresses=''" -l "$dir/log" -w start >/dev/null
trap '"${como[@]}" "$bin/pg_ctl" -D "$dir/d" -m immediate stop >/dev/null; rm -rf "$dir"' EXIT
sql() { psql -q -h "$dir" -p "$porta" -U postgres -v ON_ERROR_STOP=1 "$@"; }
sql -f "$aqui/sentinela_riscos_base.sql"
sql -f "$aqui/../sentinela_riscos.sql"
sql -f "$aqui/../sentinela_riscos.sql" 2>/dev/null   # rodar duas vezes não pode quebrar
sql -tA -o /dev/null ${EXEMPLO:+-v exemplo=1} -f "$aqui/sentinela_riscos_teste.sql" 2>&1 | sed 's/^psql.*NOTICE: *//'
echo "Todos os testes passaram."
