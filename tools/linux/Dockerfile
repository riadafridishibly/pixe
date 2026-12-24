# Builds and runs pixe for Linux; see tools/linux/run.sh. Debian sid, because
# pixe needs SDL 3.4 and libjpeg-turbo 3. Mesa's llvmpipe is the GPU.
FROM debian:sid
ARG ODIN=dev-2026-12
ARG TARGETARCH
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
	ca-certificates curl git clang make glslc \
	libsdl3-dev libturbojpeg0-dev libpng-dev libwebp-dev liblcms2-dev libsqlite3-dev \
	mesa-vulkan-drivers fonts-dejavu-core xvfb xauth xdotool imagemagick \
	&& rm -rf /var/lib/apt/lists/*
RUN mkdir /opt/odin && curl -fsSL https://github.com/odin-lang/Odin/releases/download/$ODIN/odin-linux-$TARGETARCH-$ODIN.tar.gz \
	| tar xz -C /opt/odin --strip-components=1 \
	&& sh /opt/odin/vendor/stb/src/build_stb.sh unix
RUN curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal
ENV PATH=/opt/odin:/root/.cargo/bin:$PATH XDG_RUNTIME_DIR=/tmp
WORKDIR /w
