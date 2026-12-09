FROM node:22-alpine AS build
WORKDIR /workspace
COPY package.json package-lock.json ./

RUN npm ci
COPY tsconfig.json ./
COPY src ./src
COPY adapters ./adapters
RUN npm run build

FROM node:22-alpine AS runtime
ENV NODE_ENV=production
WORKDIR /app
COPY package.json package-lock.json ./
RUN npm ci --omit=dev && npm cache clean --force
COPY --from=build --chown=node:node /workspace/dist ./dist
COPY --from=build --chown=node:node /workspace/adapters/reliability.mjs ./dist/adapters/reliability.mjs
USER node
EXPOSE 8080
CMD ["node", "dist/src/server.js"]
