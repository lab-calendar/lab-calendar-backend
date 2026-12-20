FROM eclipse-temurin:17-jdk AS build
WORKDIR /app

# 의존성 목록만 먼저 들인다. 아래 resolveDependencies 레이어는 이 파일들이 그대로인
# 한 재사용되므로, 소스만 바뀐 빌드는 의존성을 다시 받지 않는다 (KAN-110).
#
# 전에는 COPY src 가 gradle 실행 앞에 있어서 소스 한 줄만 고쳐도 247MB 를 Maven
# Central 에서 다시 받았고, 그러다 429 Too Many Requests 에 막히곤 했다.
COPY gradlew settings.gradle build.gradle ./
COPY gradle ./gradle
RUN chmod +x gradlew
RUN ./gradlew --no-daemon resolveDependencies

# 소스는 여기서부터. 이 아래 레이어만 소스 변경에 무효화된다.
COPY src ./src
RUN ./gradlew --no-daemon bootJar -x test

FROM eclipse-temurin:17-jre-alpine
WORKDIR /app
COPY --from=build /app/build/libs/*.jar app.jar
EXPOSE 8080
ENTRYPOINT ["java", "-Xmx400m", "-jar", "app.jar"]
