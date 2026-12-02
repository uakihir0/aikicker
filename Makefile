# aikicker commands. Run `make help` for the list.

INTERVAL ?= 5m
CONFIG   ?= aikicker.yaml
STATE    ?= .aikicker/state.json
LOG      ?= .aikicker/watch.log

CLI   := node --env-file-if-exists=.env src/cli.ts
ARGS  := -c $(CONFIG) -s $(STATE)
MATCH := cli.ts watch

.DEFAULT_GOAL := help
.PHONY: help install validate run dry-run watch start stop restart status logs test typecheck check

help: ## Show this help
	@grep -E '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*## "} {printf "  make %-10s %s\n", $$1, $$2}'

install: ## Install dependencies
	pnpm install

validate: ## Validate the config
	$(CLI) validate $(ARGS)

run: ## Run one monitoring tick now
	$(CLI) run $(ARGS)

dry-run: ## Run one tick without messaging Devin or saving state
	$(CLI) run --dry-run $(ARGS)

watch: ## Watch in the foreground (Ctrl-C to stop)
	$(CLI) watch -i $(INTERVAL) $(ARGS)

start: ## Start watching in the background (log: .aikicker/watch.log)
	@if pgrep -f "$(MATCH)" >/dev/null; then \
		echo "already running (pid $$(pgrep -f "$(MATCH)" | xargs))"; exit 0; \
	fi; \
	mkdir -p $(dir $(LOG)); \
	nohup $(CLI) watch -i $(INTERVAL) $(ARGS) >> $(LOG) 2>&1 < /dev/null & \
	sleep 1; \
	if pgrep -f "$(MATCH)" >/dev/null; then \
		echo "started (pid $$(pgrep -f "$(MATCH)" | xargs), every $(INTERVAL), log: $(LOG))"; \
	else \
		echo "failed to start; see $(LOG)"; tail -5 $(LOG); exit 1; \
	fi

stop: ## Stop the background watcher (after the current tick)
	@if ! pgrep -f "$(MATCH)" >/dev/null; then echo "not running"; exit 0; fi; \
	pkill -TERM -f "$(MATCH)"; \
	for i in $$(seq 1 120); do \
		pgrep -f "$(MATCH)" >/dev/null || { echo "stopped"; exit 0; }; \
		sleep 1; \
	done; \
	echo "still running after 120s (a tick may be in progress); run 'make stop' again to force"; exit 1

restart: stop start ## Restart the background watcher (after code or .env changes)

status: ## Show whether the watcher is running and the latest log
	@if pgrep -f "$(MATCH)" >/dev/null; then \
		echo "running (pid $$(pgrep -f "$(MATCH)" | xargs))"; \
	else \
		echo "NOT running"; \
	fi
	@if [ -f $(LOG) ]; then echo "--- $(LOG) (last 15 lines)"; tail -15 $(LOG); fi

logs: ## Follow the watcher log
	tail -f $(LOG)

test: ## Run the tests
	pnpm test

typecheck: ## Type-check the sources
	pnpm typecheck

check: typecheck test ## Type-check and test
