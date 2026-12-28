# syntax=docker/dockerfile:1.7

# ──────────────────────────────────────────────────────────── builder
# Compiles the backend ahead of time to one native executable and builds the
# frontend. Both run under Bun, so this stage needs no Node and no compiler
# toolchain: nothing in the dependency tree is a native module.
FROM oven/bun:1.5.0-alpine AS builder

WORKDIR /app

# Manifests first so dependency install caches across source changes.
COPY package.json bun.lock tsconfig.json ./
COPY backend/package.json ./backend/
COPY frontend/package.json ./frontend/

RUN --mount=type=cache,id=bun,target=/root/.bun/install/cache \
    bun install --frozen-lockfile

COPY backend ./backend
COPY frontend ./frontend

# One native executable (`bun compile`, Bun 1.5's AOT compiler), carrying its
# own runtime. schema.sql and the migrations are imported as text, so they are
# compiled in rather than copied alongside, and music-metadata — the only
# runtime dependency — is compiled in as well, so the runtime stage needs
# neither node_modules nor Bun. `--trim` drops the Bun and Node APIs the server
# never calls; `--no-compile-autoload-dotenv` keeps a stray .env in the image
# or a bind mount from overriding the configuration below. The build also
# type-checks, so a type error fails the image build.
RUN cd backend && bun run build:bin

# VITE_* env vars are read by Vite at build time and baked into the bundle.
# - VITE_DEFAULT_MUSIC_ROOT: in-container mount point used by the sync flow.
# - VITE_IS_INSIDE_DOCKER:  marker so the frontend can short-circuit the sync
#   prompt entirely; the host-side bind mount is what changes between
#   machines, not /music itself.
ENV VITE_DEFAULT_MUSIC_ROOT=/music \
    VITE_IS_INSIDE_DOCKER=1
RUN cd frontend && bunx --bun vite build

# ──────────────────────────────────────────────────────────── runtime
# Plain Alpine: the executable needs only musl plus the C++ runtime. Keep this
# on the same Alpine release as the builder image above, so the libstdc++ the
# binary was linked against matches the one it loads.
FROM alpine:3.24

RUN apk add --no-cache libstdc++ libgcc

WORKDIR /app

# The frontend stays on disk: the server reads it from
# SPINDLE_FRONTEND_STATIC_DIR at runtime, with ETag and Cache-Control taken
# from each file.
COPY --from=builder /app/backend/dist/spindle  ./spindle
COPY --from=builder /app/frontend/dist         ./frontend/dist

ENV NODE_ENV=production \
    PORT=1990 \
    DATA_ROOT=/data \
    SPINDLE_FRONTEND_STATIC_DIR=/app/frontend/dist

EXPOSE 1990
VOLUME ["/data", "/music"]

# No init process: the server installs SIGTERM/SIGINT handlers and stops
# itself, and it spawns no children to reap.
CMD ["/app/spindle"]
