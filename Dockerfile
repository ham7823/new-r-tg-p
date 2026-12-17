FROM golang:alpine AS tproxy-builder
RUN apk add --no-cache git
WORKDIR /build
RUN git clone --depth 1 https://github.com/telegramdesktop/tproxy-server.git . \
    && if [ -d ./cmd/tproxy-server ]; then \
         CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /tproxy-server ./cmd/tproxy-server; \
       else \
         CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /tproxy-server .; \
       fi

FROM caddy:2-alpine AS caddy-bin

FROM python:3.10-slim

RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates \
    git \
    && rm -rf /var/lib/apt/lists/*

RUN git clone -b stable --depth 1 https://github.com/alexbers/mtprotoproxy.git /opt/mtprotoproxy \
    && pip install --no-cache-dir cryptography uvloop

COPY --from=tproxy-builder /tproxy-server /usr/local/bin/tproxy-server
COPY --from=caddy-bin /usr/bin/caddy /usr/local/bin/caddy

COPY site/ /srv/tproxy-site/
COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

ENV PORT=10000
ENV CARRIER_MODE=websocket
ENV PING_INTERVAL_MINUTES=13

CMD ["/entrypoint.sh"]
