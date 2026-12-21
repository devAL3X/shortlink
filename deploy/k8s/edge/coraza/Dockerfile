# coraza-spoa — движок WAF Coraza с встроенным OWASP Core Rule Set, подключается
# к HAProxy по SPOE. Собирается из исходников фиксированной версии.
FROM golang:1.26-alpine AS build
RUN apk add --no-cache git
RUN git clone --depth 1 -b v0.9.1 https://github.com/corazawaf/coraza-spoa /src
WORKDIR /src
RUN CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /coraza-spoa

FROM alpine:3.22
COPY --from=build /coraza-spoa /
COPY config.yaml /config.yaml
USER 10001
ENTRYPOINT ["/coraza-spoa", "--config", "/config.yaml"]
