# The background worker (scripts/worker.mjs): every scheduled job of the platform in one container.
# Build from the repository root: docker compose -f deploy/worker/compose.yml up -d --build
FROM node:22.22.0-bookworm-slim

ENV NODE_ENV=production
WORKDIR /app

# production dependencies exactly as locked, no install scripts; then the web app's packages (Next, React) are
# removed in the same step: the jobs import only pg (and Node's own modules)
COPY package.json package-lock.json ./
RUN npm ci --omit=dev --ignore-scripts \
 && node -e "const f='package.json',p=require('./'+f);for(const k of ['next','react','react-dom','server-only'])delete p.dependencies[k];require('fs').writeFileSync(f,JSON.stringify(p,null,2))" \
 && npm prune --omit=dev --ignore-scripts \
 && npm cache clean --force

# what the jobs need: the scripts and the pure libraries they import (no app, no tests, no secrets)
COPY scripts ./scripts
COPY src/lib ./src/lib
COPY src/modules/status ./src/modules/status
RUN mkdir -p /app/.outbox && chown node:node /app/.outbox

USER node

# healthy = the worker beat in the database within 3 minutes
HEALTHCHECK --interval=60s --timeout=20s --start-period=120s --retries=3 CMD ["node", "scripts/worker.mjs", "--health"]

CMD ["node", "scripts/worker.mjs"]
