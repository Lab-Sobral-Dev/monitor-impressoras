# Versão + digest: o build é sempre o mesmo. O Dependabot propõe a troca do digest.
FROM node:24-alpine@sha256:deb5d6677935319519001805859a80efb24b45a7e9e291f574809f3b938eba6f AS dependencias
# Só para compilar o sqlite3 se não houver binário pronto; não vai para a imagem final
RUN apk add --no-cache python3 make g++
WORKDIR /app/backend
COPY backend/package*.json ./
RUN npm ci --omit=dev

FROM node:24-alpine@sha256:deb5d6677935319519001805859a80efb24b45a7e9e291f574809f3b938eba6f
WORKDIR /app/backend
COPY --from=dependencias /app/backend/node_modules ./node_modules
COPY backend ./
COPY frontend /app/frontend

RUN mkdir -p /data && chown node:node /data

# Commit em execução, mostrado no GET /api/saude (o .git não entra na imagem):
# APP_COMMIT=$(git rev-parse --short HEAD) docker compose up -d --build
ARG APP_COMMIT=
ENV APP_COMMIT=$APP_COMMIT

ENV DATABASE_PATH=/data/banco.db
ENV PORT=3000

USER node

EXPOSE 3000

HEALTHCHECK --interval=30s --timeout=5s --start-period=15s --retries=3 \
  CMD wget -qO- http://localhost:3000/ > /dev/null || exit 1

CMD ["node", "server.js"]
