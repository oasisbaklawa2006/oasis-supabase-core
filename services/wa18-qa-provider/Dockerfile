FROM node:22-bookworm-slim
WORKDIR /app
COPY --chown=node:node scripts/wa18-provider-candidate/transport.mjs scripts/wa18-provider-candidate/rpc-authority.mjs ./scripts/wa18-provider-candidate/
COPY --chown=node:node services/wa18-qa-provider/service.mjs services/wa18-qa-provider/server.mjs ./services/wa18-qa-provider/
USER node
EXPOSE 8080
CMD ["node","services/wa18-qa-provider/server.mjs"]
