# The Cloud Firestore emulator as a container image.
#
# firebase-tools downloads the emulator jar and verifies its digest. The version is the one
# CI pins in .github/actions/firestore-emulator, so the example runs the emulator CI tests against.

FROM node:22-slim AS download
ARG FIREBASE_TOOLS_VERSION=15.39.0
RUN npx --yes "firebase-tools@${FIREBASE_TOOLS_VERSION}" setup:emulators:firestore \
 && mv /root/.cache/firebase/emulators/cloud-firestore-emulator-*.jar /emulator.jar

FROM eclipse-temurin:21-jre
COPY --from=download /emulator.jar /emulator.jar
EXPOSE 8086
ENTRYPOINT ["java", "-jar", "/emulator.jar", "--host=0.0.0.0", "--port=8086"]
