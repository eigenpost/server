# The test's mail client and browser, and the web site that was on the server before the install. Alpine
# rather than scratch: the test keeps the client's container running with tail, a shell tool.
FROM golang:1.27.5-alpine AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY *.go ./
RUN CGO_ENABLED=0 go build -trimpath -o /client .

FROM alpine:3.20
COPY --from=build /client /client
