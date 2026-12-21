FROM node:24.24-alpine

WORKDIR /app
ENV NODE_ENV=production

COPY package.json ./
RUN npm install --omit=dev --no-audit --no-fund && npm cache clean --force

COPY src ./src

# Numeric, non-root user. No shell, no home directory needed.
USER 10001:10001
EXPOSE 8080

CMD ["node", "src/server.js"]
