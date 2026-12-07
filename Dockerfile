FROM alpine:3.23 AS builder
RUN apk add --no-cache build-base curl-dev openssl-dev linux-headers git ca-certificates
WORKDIR /build
COPY . /source/
RUN if [ -d /source/snac2 ]; then \
        cp -a /source/snac2/. /build/; \
    else \
        git clone --depth 1 https://codeberg.org/grunfink/snac2.git /build; \
    fi \
    && patch --batch --forward -p1 < /source/docker/snac-dns.patch \
    && make CFLAGS="-O2 -Wall -Wextra -pedantic" CPPFLAGS="-DWITH_LINUX_SANDBOX"

FROM alpine:3.23
RUN apk add --no-cache ca-certificates curl jq libcrypto3 tzdata \
    && addgroup -g 1000 snac \
    && adduser -D -u 1000 -G snac snac
COPY --from=builder /build/snac /usr/local/bin/snac
COPY --from=builder /build/po/ /usr/local/share/snac/po/
COPY --from=builder /build/doc/snac.1 /usr/local/share/man/man1/
COPY --from=builder /build/doc/snac.5 /usr/local/share/man/man5/
COPY --from=builder /build/doc/snac.8 /usr/local/share/man/man8/
COPY --chmod=755 docker/entrypoint.sh /usr/local/bin/entrypoint.sh
COPY --chmod=755 docker/import-csv.sh /usr/local/bin/import-csv
COPY --chmod=755 docker/import-emojis.sh /usr/local/bin/import-emojis
USER snac
EXPOSE 8001
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
CMD ["httpd", "/data/snac"]
