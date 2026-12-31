# The web app as a container, for hosts that run images instead of Next.js directly (docs/deploy.md, option C).
# Build from the repository root: docker build -f deploy/web/Dockerfile -t bi-web .
FROM node:22.22.0-bookworm-slim AS build
WORKDIR /app
COPY package.json package-lock.json ./
RUN npm ci
COPY . .
RUN npm run build && npm prune --omit=dev && npm cache clean --force

FROM node:22.22.0-bookworm-slim
RUN apt-get update && apt-get install -y --no-install-recommends tesseract-ocr tesseract-ocr-fas tesseract-ocr-eng && rm -rf /var/lib/apt/lists/*
ENV NODE_ENV=production PORT=3000
WORKDIR /app
# only what `next start` needs: the build, the production packages and the public files (no sources, tests or secrets)
COPY --from=build --chown=node:node /app/package.json /app/next.config.mjs ./
COPY --from=build --chown=node:node /app/node_modules ./node_modules
COPY --from=build --chown=node:node /app/.next ./.next
COPY --from=build --chown=node:node /app/public ./public
USER node
EXPOSE 3000
# healthy = the app and its database answer (GET /api/health: db true); a stopped worker is the worker's own alarm
HEALTHCHECK --interval=60s --timeout=10s --start-period=60s --retries=3 \
  CMD ["node", "-e", "fetch('http://127.0.0.1:'+(process.env.PORT||3000)+'/api/health').then(r=>r.json()).then(j=>process.exit(j.db?0:1),()=>process.exit(1))"]
CMD ["npx", "next", "start", "-H", "0.0.0.0"]
