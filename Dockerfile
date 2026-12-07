FROM golang:1.23-alpine AS builder
WORKDIR /src
COPY go.mod ./
COPY cmd ./cmd
COPY internal ./internal
ARG VERSION=v2.0.0
RUN CGO_ENABLED=0 go build -trimpath -ldflags="-s -w -X main.version=${VERSION}" -o /out/hls-prism ./cmd/hls-prism

FROM alpine:3.20
RUN apk add --no-cache ca-certificates tzdata
WORKDIR /app
COPY --from=builder /out/hls-prism /usr/local/bin/hls-prism
ENV CONFIG_DIR=/app/config \
    LISTEN_ADDR=:8080 \
    ADMIN_ADDR=127.0.0.1:19090 \
    CACHE_MB=128 \
    MAX_CONNS_PER_TOKEN=8 \
    LOADING_MODE=off \
    TZ=Asia/Hong_Kong
EXPOSE 8080
ENTRYPOINT ["hls-prism"]
CMD ["serve"]
