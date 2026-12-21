ARG SOLC_CACHE_FROM=node@sha256:83f487e0a63425e5b4d146fb5e5be574bcbe1b7b843d3ebafdd95eaf7767a7e5
FROM ${SOLC_CACHE_FROM} AS buildcache
FROM node@sha256:83f487e0a63425e5b4d146fb5e5be574bcbe1b7b843d3ebafdd95eaf7767a7e5 AS noderuntime
FROM ghcr.io/foundry-rs/foundry@sha256:3a392c18f9b16e665e932de159fb6fa9ed972c4b4352f2f76a1a8c7ca9b57d39
USER root
ENV HOME=/root
COPY --from=noderuntime /usr/local/bin/node /usr/local/bin/node
COPY --from=noderuntime /usr/local/lib/node_modules/npm /usr/local/lib/node_modules/npm
RUN ln -s /usr/local/lib/node_modules/npm/bin/npm-cli.js /usr/local/bin/npm && \
    ln -s /usr/local/lib/node_modules/npm/bin/npx-cli.js /usr/local/bin/npx && \
    node --version
RUN --mount=type=bind,from=buildcache,source=/,target=/buildcache,ro \
    if [ -d /buildcache/root/.svm ]; then cp -R /buildcache/root/.svm /root/.svm; fi
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl && rm -rf /var/lib/apt/lists/*

WORKDIR /opt/chain-build
COPY custody/foundry.toml ./foundry.toml
COPY custody/contracts ./contracts
COPY chain/contracts/OpenForwarder.sol ./contracts/OpenForwarder.sol
RUN forge build && mkdir -p /opt/chain && cp -R out /opt/chain/out && rm -rf /opt/chain-build

WORKDIR /opt/chain
COPY custody/signer/eth-primitives.cjs /opt/chain/eth-primitives.cjs
COPY chain/seed.cjs /opt/chain/seed.cjs
COPY chain/rpc-gateway.cjs /opt/chain/rpc-gateway.cjs
COPY chain/start-chain.sh /opt/chain/start-chain.sh
RUN chmod +x /opt/chain/start-chain.sh

ENTRYPOINT ["/opt/chain/start-chain.sh"]
