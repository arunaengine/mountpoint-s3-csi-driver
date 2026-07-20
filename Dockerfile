#Copyright 2022 The Kubernetes Authors
#
#Licensed under the Apache License, Version 2.0 (the "License");
#you may not use this file except in compliance with the License.
#You may obtain a copy of the License at
#
#   http://www.apache.org/licenses/LICENSE-2.0
#
#Unless required by applicable law or agreed to in writing, software
#distributed under the License is distributed on an "AS IS" BASIS,
#WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
#See the License for the specific language governing permissions and
#limitations under the License.

ARG MOUNTPOINT_VERSION=1.18.0

# Download the mountpoint tarball and produce an installable directory
# Building on Amazon Linux 2 because it has an old libc version. libfuse from the os
# is being packaged up in the container and a newer version linking to a too new glibc
# can cause portability issues
FROM public.ecr.aws/amazonlinux/amazonlinux:2@sha256:a875eaecf2154f3178daf89c43431900e1b881f150c2dcecf79a17b9497e997d AS mp_builder
ARG MOUNTPOINT_VERSION
ARG TARGETARCH
ARG TARGETPLATFORM
# Pinned Mountpoint tarball checksums (see aruna/pinned-versions.env)
ARG MOUNTPOINT_SHA256_X86_64=6d8f5cdb57e03cb6fd3ab90a93438be19a58cb08572e4e308a0ec808a0cee51c
ARG MOUNTPOINT_SHA256_ARM64=acaab18e9b1050e2552d8990c4efe2c384a223a553c5a6f3b7073308203e84c9
# We need the full version of GnuPG
RUN yum install -y gzip wget gnupg2 tar fuse-libs binutils patchelf

RUN MP_ARCH=`echo ${TARGETARCH} | sed s/amd64/x86_64/` && \
    wget -q "https://s3.amazonaws.com/mountpoint-s3-release/${MOUNTPOINT_VERSION}/$MP_ARCH/mount-s3-${MOUNTPOINT_VERSION}-$MP_ARCH.tar.gz" && \
    wget -q "https://s3.amazonaws.com/mountpoint-s3-release/${MOUNTPOINT_VERSION}/$MP_ARCH/mount-s3-${MOUNTPOINT_VERSION}-$MP_ARCH.tar.gz.asc" && \
    wget -q https://s3.amazonaws.com/mountpoint-s3-release/public_keys/KEYS

# Verify the tarball against the pinned SHA-256 before trusting it
RUN MP_ARCH=`echo ${TARGETARCH} | sed s/amd64/x86_64/` && \
    case "$MP_ARCH" in \
      x86_64) MP_SHA256="${MOUNTPOINT_SHA256_X86_64}" ;; \
      arm64)  MP_SHA256="${MOUNTPOINT_SHA256_ARM64}" ;; \
      *) echo "unsupported architecture: $MP_ARCH" >&2; exit 1 ;; \
    esac && \
    echo "${MP_SHA256}  mount-s3-${MOUNTPOINT_VERSION}-$MP_ARCH.tar.gz" | sha256sum -c -

# Import the key and validate it has the fingerprint we expect
RUN gpg --import KEYS && \
    (gpg --fingerprint mountpoint-s3@amazon.com | grep "673F E406 1506 BB46 9A0E  F857 BE39 7A52 B086 DA5A")

# Verify the downloaded tarball, extract it, and fixup the binary
RUN MP_ARCH=`echo ${TARGETARCH} | sed s/amd64/x86_64/` && \
    gpg --verify mount-s3-${MOUNTPOINT_VERSION}-$MP_ARCH.tar.gz.asc && \
    mkdir -p /mountpoint-s3 && \
    tar -xvzf mount-s3-${MOUNTPOINT_VERSION}-$MP_ARCH.tar.gz -C /mountpoint-s3 && \
    # set rpath for dynamic library loading
    patchelf --set-rpath '$ORIGIN' /mountpoint-s3/bin/mount-s3

# Build driver. Use BUILDPLATFORM not TARGETPLATFORM for cross compilation
FROM --platform=$BUILDPLATFORM docker.io/library/golang:1.25.0-trixie@sha256:a733d0a3a4c2349114bfaa61b2f41bfd611d5dc4a95d0d12c485ff385bd285b3 AS builder
ARG TARGETARCH

WORKDIR /go/src/github.com/scality/mountpoint-s3-csi-driver
COPY . .
RUN --mount=type=cache,target=/root/.cache/go-build --mount=type=cache,target=/go/pkg/mod \
    TARGETARCH=${TARGETARCH} make generate-licenses bin

# `eks-distro-minimal-base-csi` includes `libfuse` and mount utils such as `umount`.
# We need to make sure to use same Amazon Linux version here and while producing Mountpoint to not have glibc compatibility issues.
FROM public.ecr.aws/eks-distro-build-tooling/eks-distro-minimal-base-csi:2025-04-17-1744916492.2@sha256:00c462aedabd7d532fee0e8fbdb3606556ce547694aee11c2ff7a2459e35ea83 AS linux-amazon
ARG MOUNTPOINT_VERSION
ENV MOUNTPOINT_VERSION=${MOUNTPOINT_VERSION}
ENV MOUNTPOINT_BIN_DIR=/mountpoint-s3/bin

# Copy license files and attribution notices first (they change less frequently)
COPY --from=builder /go/src/github.com/scality/mountpoint-s3-csi-driver/LICENSES /LICENSES
COPY --from=builder /go/src/github.com/scality/mountpoint-s3-csi-driver/NOTICE /NOTICE

# Copy Mountpoint binary
COPY --from=mp_builder /mountpoint-s3 /mountpoint-s3
# TODO: These won't be necessary with containerization.
COPY --from=mp_builder /lib64/libfuse.so.2 /mountpoint-s3/bin/
COPY --from=mp_builder /lib64/libgcc_s.so.1 /mountpoint-s3/bin/

# Copy CSI Driver binaries
COPY --from=builder /go/src/github.com/scality/mountpoint-s3-csi-driver/bin/scality-s3-csi-driver /bin/scality-s3-csi-driver
COPY --from=builder /go/src/github.com/scality/mountpoint-s3-csi-driver/bin/scality-csi-controller /bin/scality-csi-controller
COPY --from=builder /go/src/github.com/scality/mountpoint-s3-csi-driver/bin/scality-s3-csi-mounter /bin/scality-s3-csi-mounter
# TODO: This won't be necessary with containerization.
COPY --from=builder /go/src/github.com/scality/mountpoint-s3-csi-driver/bin/install-mp /bin/install-mp

ENTRYPOINT ["/bin/scality-s3-csi-driver"]
