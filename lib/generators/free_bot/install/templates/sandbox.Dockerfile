FROM ruby:3.4-slim-bookworm

RUN apt-get update \
 && apt-get install -y --no-install-recommends bash ca-certificates curl git python3 python-is-python3 tini \
    python3-requests python3-pil python3-matplotlib python3-numpy python3-pandas python3-pip python3-venv fontconfig fonts-dejavu-core \
 && rm -rf /var/lib/apt/lists/* \
 && mkdir -p /workspace

WORKDIR /workspace
ENTRYPOINT ["/usr/bin/tini", "--"]
CMD ["sleep", "infinity"]
