# Small docker image specification to generate certificates on system that does include docker but not Java or OpenSSL
# docker build . -t "mydockerimage"
# docker run --rm -v $PWD/ca:/ca:z mydockerimage bash generate-trustchain.sh

FROM alpine:3.25

RUN apk update && \
    apk add --no-cache openssl bash openjdk17-jre-base && \
    rm -rf /var/cache/apk/*

VOLUME /ca

COPY conf /conf
COPY generate-trustchain.sh /generate-trustchain.sh
