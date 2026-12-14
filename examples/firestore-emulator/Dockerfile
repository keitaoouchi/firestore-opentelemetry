# The Cloud Firestore emulator as a container image.
#
# firebase-tools downloads the emulator jar and verifies its digest. The version is the one
# CI pins in .github/actions/firestore-emulator, so the example runs the emulator CI tests against.

FROM node:22-slim AS download
ARG FIREBASE_TOOLS_VERSION=15.39.0
RUN bash -euo pipefail -c '\
  npx --yes "firebase-tools@${FIREBASE_TOOLS_VERSION}" setup:emulators:firestore && \
  shopt -s nullglob && \
  jars=(/root/.cache/firebase/emulators/cloud-firestore-emulator-*.jar) && \
  [ "${#jars[@]}" -eq 1 ] && \
  mv "${jars[0]}" /emulator.jar'

FROM eclipse-temurin:21-jre
RUN useradd --create-home --shell /bin/sh emulator
COPY --from=download /emulator.jar /emulator.jar
USER emulator
EXPOSE 8086
ENTRYPOINT ["java", "-jar", "/emulator.jar", "--host=0.0.0.0", "--port=8086"]
