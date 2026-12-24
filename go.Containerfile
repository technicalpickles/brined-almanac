# The Go port's image. Containerfile is Rust's, which is what production runs.
FROM golang:1.26.4-bookworm AS build

WORKDIR /src

# Modules first: this layer is reused until go.mod or go.sum change.
COPY go.mod go.sum ./
RUN go mod download

COPY . .
RUN CGO_ENABLED=0 go build -trimpath -o /out/brined-almanac ./cmd/brined-almanac

FROM debian:bookworm-slim

# No `task`: only the taskwarrior route runs it, and production's tasks go to skift.
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates curl \
    && rm -rf /var/lib/apt/lists/* \
    && useradd -r -u 10001 almanac \
    && mkdir -p /var/lib/brined-almanac/taskchampion /var/lib/brined-almanac/bugsink /var/lib/brined-almanac/host-state \
    && chown almanac /var/lib/brined-almanac/taskchampion /var/lib/brined-almanac/bugsink /var/lib/brined-almanac/host-state

COPY --from=build /out/brined-almanac /usr/local/bin/

USER almanac
ENTRYPOINT ["brined-almanac"]
CMD ["run"]
