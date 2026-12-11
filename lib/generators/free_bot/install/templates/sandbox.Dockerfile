FROM ruby:3.4-slim-bookworm

RUN apt-get update \
 && apt-get install -y --no-install-recommends bash ca-certificates curl git tini \
 && rm -rf /var/lib/apt/lists/* \
 && mkdir -p /workspace

WORKDIR /workspace
ENTRYPOINT ["/usr/bin/tini", "--"]
CMD ["sleep", "infinity"]
