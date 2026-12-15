# yb-partition-archiver — common tasks
SHELL   := /bin/bash
VERSION ?= $(shell git describe --tags --always --dirty 2>/dev/null || echo dev)
COMPOSE ?= $(shell docker compose version >/dev/null 2>&1 && echo "docker compose" || echo docker-compose)
IMAGE   ?= yb-partition-archiver
YB_VERSION ?= 2026.1.2.0-b137

SCRIPTS := archive_partitions.sh restore_partition.sh demo/run_demo.sh
PACKAGE_FILES := archive_partitions.sh restore_partition.sh archive.env tables.list \
                 pgpass.example crontab.example README.md sql k8s

.PHONY: help demo demo-postgres walkthrough down lint package image clean

help:            ## list targets
	@grep -E '^[a-z-]+:.*##' $(MAKEFILE_LIST) | awk -F':.*## ' '{printf "  %-14s %s\n", $$1, $$2}'

demo:            ## end-to-end demo on two YugabyteDB clusters (Docker)
	COMPOSE="$(COMPOSE)" ./demo/run_demo.sh yugabyte

demo-postgres:   ## same demo on PostgreSQL 16 (fast)
	COMPOSE="$(COMPOSE)" ./demo/run_demo.sh postgres

walkthrough:     ## YugabyteDB demo, pausing between steps (for presenting)
	COMPOSE="$(COMPOSE)" PAUSE=true ./demo/run_demo.sh yugabyte

down:            ## stop and remove the demo containers and volumes
	-$(COMPOSE) -f demo/compose.yugabyte.yml down -v --remove-orphans
	-$(COMPOSE) -f demo/compose.postgres.yml down -v --remove-orphans

lint:            ## bash -n and ShellCheck (local binary, else the container image)
	@for f in $(SCRIPTS); do bash -n "$$f" || exit 1; done
	@if command -v shellcheck >/dev/null; then shellcheck -S warning $(SCRIPTS); \
	 else docker run --rm -v "$$PWD:/mnt:ro" -w /mnt koalaman/shellcheck:stable -S warning $(SCRIPTS); fi
	@echo "lint OK"

package:         ## dist/yb-partition-archiver-<version>.tar.gz (the runbook's install bundle)
	@rm -rf dist/stage && mkdir -p dist/stage/yb-partition-archiver
	@cp -R $(PACKAGE_FILES) dist/stage/yb-partition-archiver/
	@cp docs/runbook.pdf "dist/stage/yb-partition-archiver/Automated Partition Archiving for YugabyteDB Runbook.pdf"
	@tar -C dist/stage -czf dist/yb-partition-archiver-$(VERSION).tar.gz yb-partition-archiver
	@rm -rf dist/stage
	@echo "dist/yb-partition-archiver-$(VERSION).tar.gz"

image:           ## build the Kubernetes job image
	docker build -f k8s/Dockerfile --build-arg YB_VERSION=$(YB_VERSION) -t $(IMAGE):$(VERSION) .

clean:           ## remove build output
	rm -rf dist
