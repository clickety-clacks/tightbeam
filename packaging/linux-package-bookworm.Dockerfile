# Reuse the whole OTP installation from the Bookworm build for the intended OTP
# patch. The registry pairs this patch with Elixir 1.19.7. Use the official
# OTP 28 build of the project's Elixir 1.19.5 instead.
ARG OTP_IMAGE=hexpm/elixir@sha256:30af94d88fbaf5a54dbaea725dccd34f6cdf19c06e13315b93d3d011a61257f3
ARG RUST_IMAGE=rust@sha256:e8e9a26557403bec5a37ba8b0c3f57ec0992f984ade7dee820071ab418a86b85
FROM ${OTP_IMAGE} AS otp
FROM ${RUST_IMAGE} AS builder
ARG OTP_IMAGE
ARG RUST_IMAGE
ENV TIGHTBEAM_OTP_IMAGE=${OTP_IMAGE} TIGHTBEAM_RUST_IMAGE=${RUST_IMAGE}
COPY --from=otp /usr/local/lib/erlang/ /usr/local/lib/erlang/
ENV PATH=/opt/elixir/bin:/usr/local/lib/erlang/bin:${PATH}
ENV TIGHTBEAM_ELIXIR_SHA=ca481510feb6dabc875bba43e44b25c7abafa53bd7a103639851b7aeace8a022
RUN apt-get update && apt-get install -y --no-install-recommends jq && rm -rf /var/lib/apt/lists/* \
 && curl --fail --silent --show-error --location --retry 3 \
      https://builds.hex.pm/builds/elixir/v1.19.5-otp-28.zip -o /tmp/elixir.zip \
 && printf '%s  %s\n' "$TIGHTBEAM_ELIXIR_SHA" /tmp/elixir.zip | sha256sum --check \
 && unzip -q /tmp/elixir.zip -d /opt/elixir && rm /tmp/elixir.zip
