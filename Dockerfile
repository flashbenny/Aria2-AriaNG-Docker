# Alpine base; override ALPINE_VERSION (e.g. 3.18) if a newer musl misbehaves on an old NAS kernel
ARG ALPINE_VERSION=latest
FROM alpine:${ALPINE_VERSION}

ARG ARIANG_VERSION=1.3.15

LABEL Platform="DSM" \
      Name="Aria2" \
      WebUI="AriaNG" \
      WebUIVer="${ARIANG_VERSION}" \
      org.opencontainers.image.source="https://github.com/flashbenny/Aria2-AriaNG-Docker"

WORKDIR /

RUN apk add --no-cache aria2 darkhttpd wget unzip && \
    mkdir -p /conf /download /AriaNG /etc/aria2 && \
    wget -q "https://github.com/mayswind/AriaNg/releases/download/${ARIANG_VERSION}/AriaNg-${ARIANG_VERSION}.zip" -O /tmp/ariang.zip && \
    unzip -o -d /AriaNG /tmp/ariang.zip && \
    apk del wget unzip && \
    rm /tmp/ariang.zip

# Defaults live outside /conf (a user volume) so upgrades never get shadowed by stale copies
COPY aria2.conf /etc/aria2/aria2.conf.default
COPY aria2ui.sh /usr/local/bin/aria2ui.sh

RUN chmod +x /usr/local/bin/aria2ui.sh

# /AriaNG is deliberately not a volume: the web UI ships with the image
VOLUME ["/conf", "/download"]

EXPOSE 6800 18800 6901

CMD ["/usr/local/bin/aria2ui.sh"]
