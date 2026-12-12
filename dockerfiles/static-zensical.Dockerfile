# syntax=docker/dockerfile:1

FROM python:3.13-slim AS builder

WORKDIR /app

RUN pip install --no-cache-dir zensical

COPY . .
RUN zensical build --clean

FROM nginxinc/nginx-unprivileged:alpine AS runner

COPY --from=builder --chown=nginx:nginx /app/site /usr/share/nginx/html

EXPOSE 8080

HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
  CMD wget -qO- http://127.0.0.1:8080/ >/dev/null || exit 1