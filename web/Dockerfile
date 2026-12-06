# ==============================================================================
# Stage 1: 从源码编译 zhlynn/zsign CLI（基于 Debian Bookworm + OpenSSL 3 + zlib）
# ==============================================================================
FROM node:22-bookworm-slim AS zsign-builder

RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates \
    git \
    g++ \
    gcc \
    make \
    pkg-config \
    libssl-dev \
    zlib1g-dev \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /src
RUN git clone --depth 1 https://github.com/zhlynn/zsign.git /src/zsign \
    && make -C /src/zsign/build/linux -j"$(nproc)" \
    && /src/zsign/bin/zsign -v

# ==============================================================================
# Stage 2: 编译 Web TypeScript 服务端代码
# ==============================================================================
FROM node:22-bookworm-slim AS web-builder

WORKDIR /app
COPY package.json package-lock.json* ./
RUN npm install

COPY tsconfig.json ./
COPY src ./src
RUN npm run build && npm prune --omit=dev

# ==============================================================================
# Stage 3: 生产运行镜像（最小化攻击面）
# ==============================================================================
FROM node:22-bookworm-slim AS runner

RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates \
    libssl3 \
    zlib1g \
    && rm -rf /var/lib/apt/lists/*

COPY --from=zsign-builder /src/zsign/bin/zsign /usr/local/bin/zsign

WORKDIR /app
ENV NODE_ENV=production
ENV PORT=3000
ENV ZSIGN_BIN=/usr/local/bin/zsign

COPY --from=web-builder /app/package.json ./package.json
COPY --from=web-builder /app/node_modules ./node_modules
COPY --from=web-builder /app/dist ./dist
COPY public ./public
COPY assets ./assets

RUN mkdir -p /tmp/swiftsigner_runtime && chown -R node:node /app /tmp/swiftsigner_runtime
USER node

EXPOSE 3000
CMD ["node", "dist/server.js"]
