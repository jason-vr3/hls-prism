FROM --platform=$BUILDPLATFORM golang:1.23-alpine AS builder
WORKDIR /src
COPY go.mod ./
COPY cmd ./cmd
COPY internal ./internal
ARG VERSION=v2.4.0
ARG TARGETARCH
ARG TARGETVARIANT
RUN CGO_ENABLED=0 GOOS=linux GOARCH=$TARGETARCH GOARM=${TARGETVARIANT#v} go build -trimpath -ldflags="-s -w -X main.version=${VERSION}" -o /out/hls-prism ./cmd/hls-prism

FROM alpine:3.20
RUN apk add --no-cache ca-certificates tzdata
WORKDIR /app
COPY --from=builder /out/hls-prism /usr/local/bin/hls-prism
ENV CONFIG_DIR=/app/config \
    LISTEN_ADDR=:8080 \
    ADMIN_ADDR=127.0.0.1:19090 \
    CACHE_MB=128 \
    MAX_CONNS_PER_TOKEN=8 \
    TZ=Asia/Hong_Kong
EXPOSE 8080
ENTRYPOINT ["hls-prism"]
CMD ["serve"]
