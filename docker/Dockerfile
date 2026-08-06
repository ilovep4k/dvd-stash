# DVDtoMP4 engine — the full rip + catalogue pipeline, containerized.
# Runs anywhere Docker runs (Synology NAS included). Build from the repo root:
#   docker build -f docker/Dockerfile -t dvdtomp4 .
#
# libdvdcss is compiled from the VideoLAN source (not in Debian's repos);
# HandBrake's libdvdread dlopens libdvdcss.so.2 at runtime to decrypt CSS ISOs.
# trixie, not bookworm: bookworm's HandBrake 1.6 predates --no-multi-pass and
# chokes on preset files exported by modern HandBrake; trixie ships 1.9.
FROM debian:trixie-slim AS dvdcss
ARG DVDCSS_VERSION=1.4.3
RUN apt-get update && apt-get install -y --no-install-recommends \
        gcc make curl ca-certificates bzip2 libc6-dev \
    && rm -rf /var/lib/apt/lists/*
RUN curl -fsSLO "https://download.videolan.org/pub/libdvdcss/${DVDCSS_VERSION}/libdvdcss-${DVDCSS_VERSION}.tar.bz2" \
    && tar xf "libdvdcss-${DVDCSS_VERSION}.tar.bz2" \
    && cd "libdvdcss-${DVDCSS_VERSION}" \
    && ./configure --prefix=/usr/local >/dev/null \
    && make -j"$(nproc)" >/dev/null \
    && make install >/dev/null

FROM debian:trixie-slim
RUN apt-get update && apt-get install -y --no-install-recommends \
        handbrake-cli \
        ffmpeg \
        jq \
        p7zip-full \
        fonts-dejavu-core \
    && rm -rf /var/lib/apt/lists/*
COPY --from=dvdcss /usr/local/lib/libdvdcss.so* /usr/local/lib/
RUN ldconfig

# The same preset the macOS app imports — one encode contract everywhere.
COPY handbrake/UserPresets.json /app/handbrake/UserPresets.json

COPY docker/entrypoint.sh /usr/local/bin/entrypoint
COPY docker/rip.sh        /usr/local/bin/rip
COPY docker/catalog.sh    /usr/local/bin/catalog
COPY docker/contactsheet.sh /usr/local/bin/contactsheet
COPY docker/scene-starts.sh /usr/local/bin/scene-starts
RUN chmod +x /usr/local/bin/entrypoint /usr/local/bin/rip /usr/local/bin/catalog \
             /usr/local/bin/contactsheet /usr/local/bin/scene-starts

# Defaults mirror the app's AppSettings; override per-run with -e.
ENV PRESET_FILE=/app/handbrake/UserPresets.json \
    PRESET_NAME="DVD TO MP4 final" \
    MIN_TITLE_SECONDS=30 \
    FAST_DEINTERLACE=1 \
    CATALOGUE_CONTACT_SHEETS=1 \
    CATALOGUE_SCENES=1 \
    CATALOGUE_PHOTOS=1 \
    CATALOGUE_MENUS=1 \
    CATALOGUE_MENU_VIDEO=1 \
    CATALOGUE_MENU_SECONDS=12

ENTRYPOINT ["entrypoint"]
CMD ["queue", "/library"]
