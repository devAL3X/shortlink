.PHONY: up down reset test

up:        # поднять стенд в kind
	deploy/k8s/up.sh

down:
	kind delete cluster --name shortlink

reset: down up

test:
	go vet ./...
	go test ./...
