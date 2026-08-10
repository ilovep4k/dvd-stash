# DVD Stash core — headless: the library server, the web UI, and the
# scan/rip/encode pipelines on any Docker host (built for the NAS case).
#
# HandBrakeCLI + ffmpeg come from Debian. makemkvcon is OPTIONAL and not
# baked in (MakeMKV's EULA wants the user to accept it): mount a makemkv
# install at /opt/makemkv or run rips on a machine that has it — every
# other feature works without it, and the core logs the honest reason a
# rip step can't run.
FROM node:20-bookworm-slim AS build
WORKDIR /app
COPY package.json tsconfig.base.json ./
COPY packages/contracts ./packages/contracts
COPY packages/core ./packages/core
RUN npm install --no-audit --no-fund && npm run build

FROM node:20-bookworm-slim
RUN apt-get update \
 && apt-get install -y --no-install-recommends handbrake-cli ffmpeg lsdvd p7zip-full \
 && rm -rf /var/lib/apt/lists/*
WORKDIR /app
COPY --from=build /app/node_modules ./node_modules
COPY --from=build /app/packages/contracts/dist ./packages/contracts/dist
COPY --from=build /app/packages/contracts/package.json ./packages/contracts/
COPY --from=build /app/packages/core/dist ./packages/core/dist
COPY --from=build /app/packages/core/package.json ./packages/core/
COPY packages/core/web ./packages/core/web
COPY packages/core/presets ./packages/core/presets
ENV STASH_LIBRARY=/library
ENV STASH_DATA=/config
ENV STASH_SCRAPERS=/config/scrapers
ENV STASH_PORT=8790
ENV PATH="/opt/makemkv/bin:${PATH}"
EXPOSE 8790
CMD ["node", "packages/core/dist/main.js"]
