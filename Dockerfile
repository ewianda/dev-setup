# Test harness for bootstrap.sh — runs the file-copy/agent steps as a non-root
# user in a clean Ubuntu container and asserts the results.
FROM ubuntu:22.04

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y --no-install-recommends \
        sudo bash curl git ca-certificates \
    && apt-get clean && rm -rf /var/lib/apt/lists/*

# Non-root user with passwordless sudo (bootstrap uses sudo for apt steps)
RUN useradd -m -s /bin/bash testuser \
    && echo "testuser ALL=(ALL) NOPASSWD:ALL" >> /etc/sudoers

USER testuser
WORKDIR /home/testuser/dev-setup

# Bring the repo in (respects .dockerignore)
COPY --chown=testuser:testuser . .

# Default: run the offline-safe steps and verify the agent tooling landed.
CMD ["bash", "test/run.sh"]
