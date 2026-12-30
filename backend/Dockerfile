FROM maven:3.9-eclipse-temurin-21 AS builder
WORKDIR /app
COPY pom.xml .
COPY local-repo ./local-repo
# Maven 走阿里云镜像（CN 直连 central 只有百 KB/s 级）；换源改 settings.xml。
COPY settings.xml /root/.m2/settings.xml
RUN mvn dependency:go-offline -B
COPY src ./src
RUN mvn package -DskipTests -B

# 阶段6：转码 m4a 高码率档需要 libfdk_aac（系统 ffmpeg 未编入；
# 原生 aac 编码器实际码率会饱和在 ~230kbps）。在独立 stage 源码编译。
# 注意：--enable-libfdk-aac 需配合 --enable-nonfree；自部署构建。
FROM eclipse-temurin:21-jre AS ffmpeg-builder
RUN apt-get update && apt-get install -y --no-install-recommends \
        build-essential curl xz-utils pkg-config \
        libfdk-aac-dev libmp3lame-dev libopus-dev \
    && rm -rf /var/lib/apt/lists/*
RUN sed -i 's/^Types: deb$/Types: deb deb-src/' /etc/apt/sources.list.d/ubuntu.sources \
    && apt-get update \
    && cd /tmp \
    && apt-get source ffmpeg \
    && cd ffmpeg-* \
    && ./configure \
        --prefix=/usr/local \
        --disable-autodetect \
        --disable-doc \
        --disable-debug \
        --disable-x86asm \
        --disable-ffplay \
        --disable-ffprobe \
        --disable-network \
        --disable-shared \
        --enable-gpl \
        --enable-nonfree \
        --enable-libfdk-aac \
        --enable-libmp3lame \
        --enable-libopus \
    && make -j"$(nproc)" \
    && make install \
    && rm -rf /tmp/ffmpeg-*

FROM eclipse-temurin:21-jre
# 构建信息注入：版本/构建时间由 build-info 生成，commit 与可选的版本覆盖走构建参数。
ARG APP_VERSION=""
ARG APP_COMMIT=""
ARG APP_BUILD_TIME=""
ENV APP_VERSION=$APP_VERSION \
    APP_COMMIT=$APP_COMMIT \
    APP_BUILD_TIME=$APP_BUILD_TIME
# ffmpeg 二进制动态依赖 libfdk-aac / libmp3lame / libopus，由 apt 提供运行时库。
RUN apt-get update && apt-get install -y --no-install-recommends \
        libfdk-aac2 libmp3lame0 libopus0 libmpg123-0t64 \
    && rm -rf /var/lib/apt/lists/*
COPY --from=ffmpeg-builder /usr/local/bin/ffmpeg /usr/local/bin/ffmpeg
# 复用基镜像自带的 ubuntu 用户（UID 1000，与 Dockerfile.dev / compose user 对齐）：
# temurin 已占用 UID 1000，自建 app 用户会报 "UID 1000 is not unique" 导致构建失败。
WORKDIR /app
RUN chown -R ubuntu:ubuntu /app
USER ubuntu
COPY --from=builder --chown=ubuntu:ubuntu /app/target/selfmusic-backend.jar app.jar
EXPOSE 8080
ENTRYPOINT ["java", "-jar", "app.jar"]
