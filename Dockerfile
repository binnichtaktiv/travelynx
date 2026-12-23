ARG PERL_SERIES=5.44

FROM docker.io/debian:trixie-slim AS files

ARG travelynx_version=git

COPY docker-run.sh /app/
COPY index.pl /app/
COPY lib/ /app/lib/
COPY public/ /app/public/
COPY templates/ /app/templates/
COPY share/ /app/share/
COPY ext/ /app/ext/
COPY scripts/ /app/scripts/

WORKDIR /app

# Keep the application's privacy-settings template intact. Optional instance
# templates are resolved from the local mounts by the renderer.
RUN ln -sf ../local/travelynx.conf

RUN sed -i "s/qx{git describe --dirty}/'${travelynx_version}'/" lib/Travelynx/Controller/Static.pm
RUN sed -i "s/\$self->plugin('Config');/\$self->plugin('Config'); \$self->config->{version} = '${travelynx_version}';/" lib/Travelynx.pm

FROM docker.io/perl:${PERL_SERIES}-slim-trixie AS dependencies

ARG DEBIAN_FRONTEND=noninteractive
ARG APT_LISTCHANGES_FRONTEND=none

# Docker resolves current compatible modules from cpanfile. The upstream
# Carton snapshot is not consumed by cpanm.
COPY cpanfile /app/
WORKDIR /app

RUN apt-get update && apt-get install --no-install-recommends -y \
	ca-certificates \
	cpanminus \
	gcc \
	git \
	libc6-dev \
	libdb5.3 \
	libdb5.3-dev \
	libpq5 \
	libpq-dev \
	libssl3t64 \
	libssl-dev \
	make \
	zlib1g-dev \
	libxml2 \
	libxml2-dev \
	python3 \
	python3-pyosmium \
	osmium-tool \
	&& perl "$(command -v cpanm)" --from https://cpan.metacpan.org/ \
		--notest --no-man-pages --installdeps . \
	&& rm -rf ~/.cpanm \
	&& apt-get purge -y \
	cpanminus \
	curl \
	gcc \
	libc6-dev \
	libdb5.3-dev \
	libpq-dev \
	libssl-dev \
	make \
	zlib1g-dev \
	&& apt-get autoremove -y \
	&& rm -rf /var/cache/apt/* /var/lib/apt/lists/*

FROM dependencies AS runtime

# Keep the application and its installed dependencies root-owned. Only the
# runtime home/cache directories need to be writable by the service user.
# Match the owner of read-only host configuration files when necessary.
ARG TRAVELYNX_UID=1000
ARG TRAVELYNX_GID=1000
RUN test "${TRAVELYNX_UID}" -gt 0 && test "${TRAVELYNX_GID}" -gt 0 \
    && groupadd --gid "${TRAVELYNX_GID}" travelynx \
    && useradd --uid "${TRAVELYNX_UID}" --gid "${TRAVELYNX_GID}" \
        --home-dir /home/travelynx --create-home --no-log-init \
        --shell /usr/sbin/nologin travelynx \
    && install -d -m 0750 -o travelynx -g travelynx /var/cache/travelynx

COPY --from=files /app/ /app/

# Prepare immutable, content-addressed frontend files after dependency installation.
RUN perl scripts/prepare-assets.pl

ENV HOME=/home/travelynx
ENV TRAVELYNX_DOCKER_LOCAL=1
USER travelynx

# Fail the build rather than deploy an image with inaccessible assets.
RUN test "$(id -u)" -ne 0 && test -w "$HOME" \
    && test -w /var/cache/travelynx && test -w /tmp \
    && test ! -w /app && test ! -w /app/lib \
    && test -f templates/privacy.html.ep && test ! -L templates/privacy.html.ep \
    && perl scripts/check-dependencies.pl \
    && perl scripts/prepare-assets.pl \
    && perl -c scripts/check-docker-runtime.pl

EXPOSE 8093

ENTRYPOINT ["/app/docker-run.sh"]
