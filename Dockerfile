FROM alpine:3.23 AS builder
RUN apk add --no-cache build-base curl-dev openssl-dev linux-headers
WORKDIR /build
COPY snac2/Makefile snac2/*.c snac2/*.h ./
RUN make CFLAGS="-O2 -Wall -Wextra -pedantic" CPPFLAGS="-DWITH_LINUX_SANDBOX"

FROM alpine:3.23
RUN apk add --no-cache ca-certificates curl jq libcrypto3 tzdata \
    && addgroup -g 1000 snac \
    && adduser -D -u 1000 -G snac snac
COPY --from=builder /build/snac /usr/local/bin/snac
COPY snac2/po/ /usr/local/share/snac/po/
COPY snac2/doc/snac.1 /usr/local/share/man/man1/
COPY snac2/doc/snac.5 /usr/local/share/man/man5/
COPY snac2/doc/snac.8 /usr/local/share/man/man8/
COPY --chmod=755 docker/entrypoint.sh /usr/local/bin/entrypoint.sh
USER snac
EXPOSE 8001
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
CMD ["httpd", "/data/snac"]
