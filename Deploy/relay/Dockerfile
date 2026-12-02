FROM golang:1.24-alpine AS builder
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY server.go ./
RUN CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /out/momo-relay .

FROM alpine:3.21
RUN apk add --no-cache ca-certificates
COPY --from=builder /out/momo-relay /usr/local/bin/momo-relay
ENV PORT=8787
EXPOSE 8787
USER nobody
ENTRYPOINT ["/usr/local/bin/momo-relay"]
