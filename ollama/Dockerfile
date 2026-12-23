# The official Ollama image without its CUDA libraries: 4.3GB of NVIDIA support
# that nothing in this project's hardware tiers can load, carried on the bundle
# media for nothing. Built only by scripts/make-offline-bundle.sh. An install with
# a connection pulls the official image.
#
# A local build has no upstream digest of its own, so the base is pinned by
# digest instead: docker refuses to build from anything else. The bundle manifest
# records that digest and this file's hash, which together say what is in it.
#
# When bumping Ollama, change the tag here AND in docker-compose.yml, and take
# the new digest from:
#   docker buildx imagetools inspect ollama/ollama:<tag>
# (or the Digest line that docker pull prints).
FROM ollama/ollama:0.32.15@sha256:57d60e686821ea81a7748a3ec8141308c8b8f95b27105713954abf7a6529e700 AS trimmed

# Vulkan stays. It is 51MB, and it is the acceleration path for the Intel iGPU on
# the prepositioned build. The tests make a renamed directory in some later
# release fail here, rather than quietly shipping the 4GB again.
RUN test -d /usr/lib/ollama/vulkan \
 && ls -d /usr/lib/ollama/*cuda* \
 && rm -rf /usr/lib/ollama/*cuda* \
 && test "$(du -sm /usr/lib/ollama | cut -f1)" -lt 300

# Flattened on purpose. Layers only add, so deleting files in a layer above the
# official ones would leave the image exactly as large as before.
FROM scratch
COPY --from=trimmed / /
ENV PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
ENV OLLAMA_HOST=0.0.0.0:11434
EXPOSE 11434
ENTRYPOINT ["/bin/ollama"]
CMD ["serve"]
