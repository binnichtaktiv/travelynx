# SPDX-License-Identifier: AGPL-3.0-or-later
# Extend the already tested application image, not the current source checkout.
ARG BASE_IMAGE
FROM ${BASE_IMAGE}

ARG IRIS_RUNTIME_USER=0
USER root
ARG DEBIAN_FRONTEND=noninteractive

COPY iris.tar.gz /tmp/iris-update.tar.gz

# Keep the normal runtime small. cpanm uses only the verified archive and
# downloads any missing dependencies from the HTTPS CPAN mirror.
# The base image may set HOME to the unprivileged user's directory. Keep
# CPAN's temporary build files in /root and restore the inherited HOME
# automatically at the end of this RUN instruction.
RUN export HOME=/root \
    && apt-get update && apt-get install --no-install-recommends -y \
    cpanminus gcc make libc6-dev libdb5.3-dev libssl-dev libpq-dev libxml2-dev \
    && perl "$(command -v cpanm)" --from https://cpan.metacpan.org/ --reinstall --notest --no-man-pages /tmp/iris-update.tar.gz \
    && rm -rf /root/.cpanm /tmp/iris-update.tar.gz \
    && apt-get purge -y cpanminus gcc make libc6-dev libdb5.3-dev libssl-dev libpq-dev libxml2-dev \
    && apt-get autoremove -y \
    && rm -rf /var/cache/apt/* /var/lib/apt/lists/*

USER ${IRIS_RUNTIME_USER}
