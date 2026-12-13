#!/bin/sh
set -eu

APT_ETC_DIR="${APT_ETC_DIR:-/etc/apt}"
APT_LISTS_DIR="${APT_LISTS_DIR:-/var/lib/apt/lists}"
LD_SO_CONF_DIR="${LD_SO_CONF_DIR:-/etc/ld.so.conf.d}"

case "${MODOFORGE_USE_CHINA_MIRRORS:-0}" in
    1|true|TRUE|yes|YES)
        use_china_mirrors=1
        ;;
    ''|0|false|FALSE|no|NO)
        use_china_mirrors=0
        ;;
    *)
        echo "error: MODOFORGE_USE_CHINA_MIRRORS must be a boolean value; got ${MODOFORGE_USE_CHINA_MIRRORS}" >&2
        exit 64
        ;;
esac

backup="$(mktemp -d)"
cleanup() {
    status=$?
    trap - EXIT
    for file in \
        "${APT_ETC_DIR}/sources.list.d/debian.sources" \
        "${APT_ETC_DIR}/sources.list" \
        "${APT_ETC_DIR}/apt.conf.d/docker-clean"; do
        saved="${backup}/${file##*/}"
        if [ -e "${saved}" ] || [ -L "${saved}" ]; then
            mv -f "${saved}" "${file}" || status=$?
        fi
    done
    rm -f "${backup}/filtered" || status=$?
    rmdir "${backup}" || status=$?
    exit "${status}"
}
trap cleanup EXIT

if [ "${use_china_mirrors}" = 1 ]; then
    for file in "${APT_ETC_DIR}/sources.list.d/debian.sources" "${APT_ETC_DIR}/sources.list"; do
        [ -f "${file}" ] || continue
        sed 's|http://deb.debian.org|http://mirrors.tuna.tsinghua.edu.cn|g; s|http://security.debian.org|http://mirrors.tuna.tsinghua.edu.cn|g' \
            "${file}" > "${backup}/filtered"
        mv "${file}" "${backup}/"
        mv "${backup}/filtered" "${file}"
    done
fi

clean="${APT_ETC_DIR}/apt.conf.d/docker-clean"
if [ -f "${clean}" ]; then
    mv "${clean}" "${backup}/"
fi

apt-get -o Acquire::Retries=5 update
attempt=1
while ! apt-get -o Acquire::Retries=5 install -y --no-install-recommends \
    fonts-dejavu-core \
    frei0r-plugins \
    libaom3 \
    libasound2 \
    libass9 \
    libavc1394-0 \
    libbluray2 \
    libbs2b0 \
    libcaca0 \
    libcdio-paranoia2 \
    libchromaprint1 \
    libcodec2-1.0 \
    libdav1d6 \
    libdc1394-25 \
    libdrm2 \
    libflite1 \
    libgme0 \
    libgnutls30 \
    libgsm1 \
    libiec61883-0 \
    libjack-jackd2-0 \
    libjxl0.7 \
    libmodplug1 \
    libmp3lame0 \
    libmysofa1 \
    libopenal1 \
    libopenjp2-7 \
    libopenmpt0 \
    libopencore-amrnb0 \
    libopencore-amrwb0 \
    libopus0 \
    libpulse0 \
    librav1e0 \
    librist4 \
    librtmp1 \
    librubberband2 \
    libshine3 \
    libsndfile1 \
    libsmbclient \
    libsnappy1v5 \
    libsoxr0 \
    libspeex1 \
    libsrt1.5-openssl \
    libssh-4 \
    libsvtav1enc1 \
    libtheora0 \
    libtwolame0 \
    libv4l-0 \
    libva2 \
    libvdpau1 \
    libvidstab1.1 \
    libvo-amrwbenc0 \
    libvorbisenc2 \
    libvpx7 \
    libvulkan1 \
    libwebp7 \
    libwebpmux3 \
    libx264-164 \
    libx265-199 \
    libxcb-shape0 \
    libxcb-shm0 \
    libxcb-xfixes0 \
    libxml2 \
    libxvidcore4 \
    libzimg2 \
    libzmq5 \
    libzvbi0 \
    ocl-icd-libopencl1; do
    test "${attempt}" -lt 3 || exit 1
    attempt=$((attempt + 1))
    apt-get -o Acquire::Retries=5 update
done

rm -rf "${APT_LISTS_DIR:?}"/*
printf '/opt/ffmpeg/lib\n' > "${LD_SO_CONF_DIR}/ffmpeg.conf"
ldconfig

ffmpeg -version
ffprobe -version
for encoder in libsvtav1 libvpx-vp9 libx264 libx265; do
    ffmpeg -hide_banner -h "encoder=${encoder}" 2>&1 \
        | grep -Fq "Encoder ${encoder}"
done
for filter in ass loudnorm subtitles zscale; do
    ffmpeg -hide_banner -h "filter=${filter}" 2>&1 \
        | grep -Fq "Filter ${filter}"
done
