# Build stage: compile a static binary. Only the binary goes into the runtime
# image, so the Go toolchain and module cache stay out of it.
FROM golang:1.27-alpine AS build

WORKDIR /src

COPY go.mod go.sum ./
RUN go mod download

COPY . ./
RUN CGO_ENABLED=0 GOOS=linux go build -trimpath -ldflags="-s -w" -o /out/app .

# Runtime stage: the provisioner only calls AWS APIs (DynamoDB, CodeBuild, SSM,
# AppSync Events/Pusher over HTTPS) and runs no external tools, so it needs
# nothing but CA certificates and tzdata, which distroless static includes.
# Runs as root, as before.
FROM gcr.io/distroless/static-debian13

WORKDIR /usr/src/app

COPY --from=build /out/app /usr/local/bin/app

CMD [ "app" ]
