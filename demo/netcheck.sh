#!/usr/bin/env bash
# Этап 4: сегментация сети и NetworkPolicy. Для каждого сегмента запускается
# тестовый под с той же меткой tier — значит, на него действуют те же правила.
source demo/lib.sh

step "Сегменты (метки tier) и правила NetworkPolicy"
k get networkpolicy -o custom-columns='ПОЛИТИКА:.metadata.name,СЕГМЕНТ:.spec.podSelector.matchLabels.tier,ТИПЫ:.spec.policyTypes[*]'
info "edge: $(k get pods -l tier=edge --no-headers | awk '{print $1}' | tr '\n' ' ')"
info "app:  $(k get pods -l tier=app --no-headers | awk '{print $1}' | tr '\n' ' ')"
info "data: $(k get pods -l tier=data --no-headers | awk '{print $1}' | tr '\n' ' ')"
info "правила внутри сегмента data точечные: репликация — только от postgres, кластер — только между нодами rabbitmq"

# probe "метки" "описание" host port ожидание(allow|deny)
probe() {
    local out
    out=$(in_pod "$1" alpine sh -c "sleep 3; nc -z -w 3 $3 $4 2>&1 && echo ALLOW || echo DENY")
    if echo "$out" | grep -q ALLOW; then
        [ "$5" = allow ] && pass "$2 — проходит" || { fail "$2 — проходит, а должен быть запрещён"; FAILURES=$((FAILURES+1)); }
    else
        [ "$5" = deny ] && pass "$2 — запрещён" || { fail "$2 — запрещён, а должен проходить"; FAILURES=$((FAILURES+1)); }
    fi
}

step "Разрешённые пути"
probe "tier=edge,app=client" "edge (frontend) -> api:8080" api 8080 allow
probe "tier=app,app=client"  "app (api, worker) -> postgres:5432" postgres-primary 5432 allow
probe "tier=app,app=client"  "app -> redis:6379" redis 6379 allow
probe "tier=app,app=client"  "app -> rabbitmq:5672" rabbitmq-0.rabbitmq 5672 allow
probe "tier=data,app=postgres" "data: postgres (standby) -> postgres (master):5432 — репликация" postgres-primary 5432 allow
probe "tier=data,app=rabbitmq" "data: rabbitmq -> rabbitmq:4369 — обмен внутри кластера" rabbitmq-2.rabbitmq 4369 allow
probe "tier=data,app=redis" "data: redis -> postgres:5432 (сосед по сегменту)" postgres-primary 5432 deny

step "Запрещённые пути"
probe "tier=edge,app=client" "edge -> postgres:5432" postgres-primary 5432 deny
probe "tier=edge,app=client" "edge -> redis:6379" redis 6379 deny
probe "tier=edge,app=client" "edge -> rabbitmq:5672" rabbitmq-0.rabbitmq 5672 deny
probe "tier=app,app=client"  "app -> frontend:8080 (обратно к входу)" frontend 8080 deny
probe "tier=app,app=client"  "app -> rabbitmq management UI:15672" rabbitmq-0.rabbitmq 15672 deny
probe "tier=data,app=client" "data -> api:8080" api 8080 deny
probe "tier=data,app=client" "data -> redis:6379 (мимо api)" redis 6379 deny
probe "tier=data,app=client" "data -> интернет 1.1.1.1:443" 1.1.1.1 443 deny

step "Наружу опубликованы только 80 и 443"
k get svc -o custom-columns='СЕРВИС:.metadata.name,ТИП:.spec.type,ПОРТЫ:.spec.ports[*].nodePort' | grep -v '<none>.*<none>'
summary
