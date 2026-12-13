# syntax=docker/dockerfile:1

ARG FFMPEG_IMAGE=ghcr.io/modoforge/ffmpeg:6.1.6
ARG BASE_IMAGE=python:3.12-slim-bookworm

FROM ${FFMPEG_IMAGE} AS ffmpeg

FROM ${BASE_IMAGE}

ARG FFMPEG_IMAGE
ARG MODOFORGE_USE_CHINA_MIRRORS=0

LABEL io.modoforge.runtime-base.ffmpeg.image="${FFMPEG_IMAGE}" \
      io.modoforge.runtime-base.ffmpeg.variant="full-gpl"

ENV PATH="/opt/ffmpeg/bin:${PATH}"

COPY --from=ffmpeg /opt/ffmpeg /opt/ffmpeg

ARG TARGETARCH
RUN --mount=type=cache,id=apt-${TARGETARCH},target=/var/cache/apt,sharing=locked \
    --mount=type=bind,source=scripts/install-ffmpeg-deps.sh,target=/tmp/install-ffmpeg-deps.sh,ro \
    /bin/sh /tmp/install-ffmpeg-deps.sh
