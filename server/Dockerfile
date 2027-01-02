# syntax=docker/dockerfile:1
FROM golang:1.26-alpine AS builder
WORKDIR /src

COPY go.mod go.sum ./
RUN go mod download

COPY . .
RUN CGO_ENABLED=0 GOOS=linux go build -trimpath -ldflags="-s -w" -o /out/cellbridge-server ./cmd/cellbridge-server && \
    mkdir -p /out/data && chmod 0700 /out/data

FROM gcr.io/distroless/static-debian12:nonroot
WORKDIR /app
COPY --from=builder /out/cellbridge-server /usr/local/bin/cellbridge-server
# Pre-populate /data owned by nonroot (65532:65532) so fresh Docker named volumes inherit write permissions on first boot
COPY --from=builder --chown=65532:65532 /out/data /data

VOLUME ["/data"]

# 8443/tcp: TLS 1.3 WebSocket Control Plane & OTA Enrollment
# 3479/udp: Pion WebRTC Single-Port ICEUDPMux Media Plane
# 3478/udp + 49152-49252/udp: Embedded pion/turn Relay Plane
# Inter-node audio prefers QUIC after WSS authentication. Publish -p 3480:3480/udp
# manually on both peers after restricting access to the opposite IPv4 address.
EXPOSE 8443/tcp 3478/udp 3479/udp 49152-49252/udp

HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
  CMD ["/usr/local/bin/cellbridge-server", "healthcheck"]

ENTRYPOINT ["/usr/local/bin/cellbridge-server"]
