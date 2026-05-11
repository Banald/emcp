# syntax=docker/dockerfile:1.7
# Multi-stage build for the eMCP server.
# The same image runs either process — `mcp-server` or `mcp-worker` — chosen
# by the CMD override in compose.yaml.
#
# Base image is pinned by digest (OWASP Docker Cheat Sheet #13 — supply
# chain). Bump the digest by finding the current one:
#   docker buildx imagetools inspect node:24-bookworm-slim | grep Digest
# or let .github/dependabot.yml auto-PR a new digest weekly.

# --- deps: production node_modules only -----------------------------------
FROM node:26-bookworm-slim@sha256:d2ec0a1766c01dad04a185c2d5558b0adace167a7f1758ce80f0017698431d06 AS deps
WORKDIR /app
COPY package.json package-lock.json ./
RUN --mount=type=cache,target=/root/.npm \
    npm ci --omit=dev --no-audit --no-fund

# --- build: compile TypeScript to dist/ -----------------------------------
FROM node:26-bookworm-slim@sha256:d2ec0a1766c01dad04a185c2d5558b0adace167a7f1758ce80f0017698431d06 AS build
WORKDIR /app
COPY package.json package-lock.json ./
RUN --mount=type=cache,target=/root/.npm \
    npm ci --no-audit --no-fund
COPY tsconfig.json ./
COPY src ./src
RUN npx tsc

# --- runtime: the final image --------------------------------------------
FROM node:26-bookworm-slim@sha256:d2ec0a1766c01dad04a185c2d5558b0adace167a7f1758ce80f0017698431d06 AS runtime

ENV NODE_ENV=production \
    EMCP_BIND_HOST=0.0.0.0 \
    EMCP_PORT=3000

# Pinned docker CLI version. The CLI talks to the host's rootless docker
# daemon via the bind-mounted socket (compose.yaml mcp-server volumes) so
# the python-execute tool can spawn sandbox containers as siblings of
# mcp-server. We install ONLY the client binary from the upstream static
# tarball — no daemon, no buildx, no compose plugin. See docs/SECURITY.md
# Rule 15 for the threat-model trade-off.
ARG DOCKER_CLI_VERSION=29.4.2
RUN apt-get update \
    && apt-get install -y --no-install-recommends tini ca-certificates curl \
    && curl -fsSL "https://download.docker.com/linux/static/stable/x86_64/docker-${DOCKER_CLI_VERSION}.tgz" \
        -o /tmp/docker.tgz \
    && tar -xzf /tmp/docker.tgz -C /tmp docker/docker \
    && install -o root -g root -m 0755 /tmp/docker/docker /usr/local/bin/docker \
    && rm -rf /tmp/docker /tmp/docker.tgz \
    && apt-get purge -y curl \
    && apt-get autoremove -y \
    && rm -rf /var/lib/apt/lists/* \
    # Strip the bundled npm CLI from the runtime image. The production
    # entrypoint is `node dist/...`; npm + npx + corepack are never
    # invoked in a running container and only drag in transitive deps
    # that show up in CVE scans (e.g. CVE-2026-33671 in npm's
    # picomatch). Shrinks the image and closes OWASP #8 surface.
    && rm -rf /usr/local/lib/node_modules/npm \
              /usr/local/lib/node_modules/corepack \
              /usr/local/bin/npm /usr/local/bin/npx /usr/local/bin/corepack \
    && groupadd --system --gid 10001 emcp \
    && useradd --system --uid 10001 --gid emcp --home-dir /app --shell /usr/sbin/nologin emcp

WORKDIR /app

COPY --from=deps --chown=emcp:emcp /app/node_modules ./node_modules
COPY --from=build --chown=emcp:emcp /app/dist ./dist
COPY --chown=emcp:emcp migrations ./migrations
COPY --chown=emcp:emcp package.json ./package.json
COPY --chown=root:root docker/entrypoint.sh /usr/local/bin/docker-entrypoint.sh
RUN chmod 0755 /usr/local/bin/docker-entrypoint.sh

USER emcp
EXPOSE 3000

ENTRYPOINT ["/usr/bin/tini", "--", "/usr/local/bin/docker-entrypoint.sh"]
CMD ["node", "dist/index.js"]
