# syntax=docker/dockerfile:1
FROM golang:1.26-alpine AS builder
WORKDIR /src

COPY go.mod go.sum ./
RUN go mod download

COPY . .
RUN CGO_ENABLED=0 GOOS=linux go build -trimpath -ldflags="-s -w" -o /out/cellbridge-server ./cmd/cellbridge-server

FROM gcr.io/distroless/static-debian12:nonroot
WORKDIR /app
COPY --from=builder /out/cellbridge-server /usr/local/bin/cellbridge-server

# 8443/tcp: TLS 1.3 WebSocket Control Plane
# 3478/udp + 49152-49252/udp: Embedded pion/turn Relay Plane
EXPOSE 8443/tcp 3478/udp 49152-49252/udp

ENTRYPOINT ["/usr/local/bin/cellbridge-server"]
