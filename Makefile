ROOT_DIR:=$(shell dirname $(realpath $(lastword $(MAKEFILE_LIST))))

.PHONY: all compile docker-compile local-compile \
        test test-locked test-provider-seam test-live docker-test local-test local-eunit test-runtime-smoke local-runtime-smoke test-demo-config test-demo-pty \
        dialyzer docker-dialyzer local-dialyzer \
        shell docker-shell local-shell \
        demo docker-demo local-demo \
        dev-upgrade local-dev-upgrade verify-release-lock purge-zombie-deps lint-secrets lint-rebar3-pin \
        lint-secrets-staged docker-build resolve-checkouts clean \
        check-emacs-locks fix-build-volume

REBAR3 ?= rebar3
export HOST_UID ?= $(shell id -u)
export HOST_GID ?= $(shell id -g)
GITLEAKS_IMAGE ?= ghcr.io/gitleaks/gitleaks:v8.30.1@sha256:c00b6bd0aeb3071cbcb79009cb16a60dd9e0a7c60e2be9ab65d25e6bc8abbb7f
GITLEAKS_MODE ?= git
GITLEAKS_SOURCE ?= .
GITLEAKS_FLAGS ?=
CHECKOUTS_OVERRIDE = docker-compose.checkouts.yml
LOCAL_PROVIDER_NAMES = lachesis erl_anthropic erl_openrouter klotho
LOCAL_PROVIDER_REPOS = $(addprefix $(ROOT_DIR)/../otakup0pe-,$(LOCAL_PROVIDER_NAMES))
LOCAL_PROVIDER_SEAM ?= $(if $(filter $(words $(LOCAL_PROVIDER_REPOS)),$(words $(wildcard $(LOCAL_PROVIDER_REPOS)))),1,0)
export LOCAL_PROVIDER_SEAM
COMPOSE_BASE ?= docker compose -f docker-compose.test.yml
COMPOSE ?= $(COMPOSE_BASE) -f $(CHECKOUTS_OVERRIDE)
COMPOSE_LOCKED = $(COMPOSE_BASE) -f docker-compose.locked.yml
export REBAR3_VERSION ?= 3.28.0
DEMO_PROJECT ?= $(notdir $(ROOT_DIR))-demo
DEMO_COMPOSE = $(COMPOSE) --project-name $(DEMO_PROJECT) -f docker-compose.demo.yml
RUNTIME_ERL_LIBS = $(ROOT_DIR)/_build/default/lib:$(ROOT_DIR)/_build/default/checkouts

# All Erlang invocations run in docker by default. The local-* targets
# exist for power users who already have OTP 27 + rebar3 on the host.

all: compile

compile: docker-compile
test: docker-test test-demo-config test-demo-pty
test-provider-seam: export LOCAL_PROVIDER_SEAM=1
test-provider-seam: test

test-live: export LOCAL_PROVIDER_SEAM=1
test-live: docker-build
	@$(MAKE) -s purge-zombie-deps
	$(COMPOSE) run --rm -e MOIRAI_LIVE=1 test \
		$(REBAR3) eunit --module=moirai_live_tests \
		--sys_config conf/moirai-test.config

dialyzer: docker-dialyzer
shell: docker-shell
demo: docker-demo

# Generate a docker-compose override that bind-mounts each
# _checkouts/* symlink target at its real host path inside the
# container so the symlinks resolve. Run before any docker action.
resolve-checkouts:
	@sh scripts/resolve-checkouts > $(CHECKOUTS_OVERRIDE)

# An unsaved Emacs buffer leaves a `.#name.erl' symlink pointing at
# user@host.pid:boot_time. rebar3 copies the test directory with `cp -RpL',
# which follows symlinks, so a lock whose target does not resolve kills the
# run with "cannot stat '.#name.erl': No such file or directory" -- an error
# naming a file that does not exist. Releases locks whose owning pid is dead
# on this host; refuses to run while any live one remains.
check-emacs-locks:
	@locks=$$( { find src/ -maxdepth 1 -name '.#*'; find test/ -name '.#*'; } 2>/dev/null ); \
	if [ -z "$$locks" ]; then exit 0; fi; \
	myh=$$(hostname); myhf=$$(hostname -f 2>/dev/null || echo "$$myh"); \
	live=""; \
	for lk in $$locks; do \
		tgt=$$(readlink "$$lk" 2>/dev/null); \
		pid=$$(printf '%s' "$$tgt" | sed -n 's/.*\.\([0-9][0-9]*\):[0-9].*/\1/p'); \
		host=$$(printf '%s' "$$tgt" | sed -n 's/^[^@]*@\(.*\)\.[0-9][0-9]*:[0-9].*/\1/p'); \
		if [ -n "$$pid" ] && { [ "$$host" = "$$myh" ] || [ "$$host" = "$$myhf" ]; } && ! kill -0 "$$pid" 2>/dev/null; then \
			echo "check-emacs-locks: releasing stale lock (dead pid $$pid on $$host): $$lk"; \
			rm -f "$$lk"; \
		else \
			live="$$live $$lk"; \
		fi; \
	done; \
	if [ -n "$$live" ]; then \
		echo "ERROR: Emacs lock files in src/ or test/ (live unsaved buffers, or unparseable) -- these break rebar3 builds:"; \
		for lk in $$live; do \
			echo "  $$lk  owner=$$(readlink "$$lk" 2>/dev/null || echo '<unreadable>')"; \
		done; \
		echo "Save or close the unsaved buffers in Emacs, then retry."; \
		echo "owner= is Emacs's user@host.pid:boot_time. On a shared tree that names WHICH session holds the file, so a blocked agent can ask its owner rather than guessing."; \
		exit 1; \
	fi

docker-build: resolve-checkouts check-emacs-locks
	$(COMPOSE) build

# Files an EARLIER root-running container left in the build volume cannot be
# deleted by the caller-uid container, and `clean' fails with a screen of
# "Permission denied". Repairs ownership in place rather than discarding the
# volume, so the cache survives. On demand -- a one-time migration artifact,
# not a per-build condition. Same `--user 0:0' idiom as purge-zombie-deps.
fix-build-volume: resolve-checkouts
	@$(COMPOSE) run --rm --no-deps -T --user 0:0 --entrypoint sh test \
		-c 'chown -R $(HOST_UID):$(HOST_GID) /app/_build /app/_checkouts'

purge-zombie-deps: resolve-checkouts
	@$(COMPOSE) run --rm --no-deps -T --user 0:0 --entrypoint sh test \
		/app/scripts/purge-zombie-deps

docker-compile: docker-build
	@$(MAKE) -s purge-zombie-deps
	$(COMPOSE) run --rm test make local-compile

docker-test: docker-build
	@$(MAKE) -s purge-zombie-deps
	$(COMPOSE) run --rm test

test-demo-config: resolve-checkouts
	$(DEMO_COMPOSE) config -q

test-demo-pty: docker-build
	@python3 scripts/pty-smoke \
		$(DEMO_COMPOSE) run --rm test make local-demo

test-runtime-smoke: docker-build
	@$(MAKE) -s purge-zombie-deps
	$(COMPOSE) run --rm test make local-runtime-smoke

docker-dialyzer: docker-build
	@$(MAKE) -s purge-zombie-deps
	$(COMPOSE) run --rm test make local-dialyzer

docker-shell: docker-build
	@$(MAKE) -s purge-zombie-deps
	$(COMPOSE) run --rm test make local-shell

docker-demo: docker-build
	@$(MAKE) -s purge-zombie-deps
	$(DEMO_COMPOSE) run --rm test make local-demo

# A fresh Compose project keeps development artifacts out of both cache volumes.
test-locked: verify-release-lock
test-locked dev-upgrade: check-emacs-locks
	@set -eu; \
	work=$$(mktemp -d "$${TMPDIR:-/tmp}/moirai-locked-XXXXXXXX"); \
	project=$$(basename "$$work" | tr '[:upper:]' '[:lower:]'); \
	compose() { $(COMPOSE_LOCKED) -p "$$project" -f docker-compose.demo.yml "$$@"; }; \
	trap 'status=$$?; compose down --volumes --rmi local || status=1; rmdir "$$work" || status=1; exit $$status' EXIT; \
	$(LOCKED_RUN)

test-locked: LOCKED_RUN = \
	compose config -q && \
	compose run --rm --build --no-deps -T -v "$(ROOT_DIR)/rebar.lock:/app/rebar.lock:ro" test make local-test && \
	python3 scripts/pty-smoke $(COMPOSE_LOCKED) -p "$$project" -f docker-compose.demo.yml \
		run --rm -v "$(ROOT_DIR)/rebar.lock:/app/rebar.lock:ro" test make local-demo

verify-release-lock:
	@sh scripts/verify-erlang-lock

export DEP ?=
dev-upgrade: LOCKED_RUN = compose run --rm --build --no-deps -T -e DEP test make local-dev-upgrade

local-dev-upgrade:
	@set -eu; \
	work=$$(mktemp -d); \
	if [ -f rebar.lock ]; then cp -p rebar.lock "$$work/rebar.lock"; fi; \
	trap 'status=$$?; if [ "$$status" -ne 0 ]; then \
		if [ -f "$$work/rebar.lock" ]; then cp -p "$$work/rebar.lock" rebar.lock; \
		else rm -f rebar.lock; fi; \
	fi; rm -r "$$work"; exit $$status' EXIT; \
	sh scripts/verify-erlang-lock --snapshot > "$$work/before"; \
	if [ -n "$DEP" ]; then $(REBAR3) unlock "$DEP"; \
	else $(REBAR3) unlock --all; fi; \
	$(REBAR3) deps; \
	$(REBAR3) lock; \
	sh scripts/verify-erlang-lock --since "$$work/before" "$DEP"

lint-secrets:
	docker run --rm \
		--user "$$(id -u):$$(id -g)" \
		--network none \
		--read-only \
		--cap-drop=ALL \
		--tmpfs /tmp:rw,noexec,nosuid,size=16m \
		-v "$(ROOT_DIR):/repo:ro" \
		-w /repo \
		$(GITLEAKS_IMAGE) $(GITLEAKS_MODE) $(GITLEAKS_SOURCE) $(GITLEAKS_FLAGS) --redact --no-banner --verbose

lint-secrets-staged: GITLEAKS_FLAGS := --pre-commit --staged
lint-secrets-staged: lint-secrets

lint-rebar3-pin:
	@set -eu; \
	pinned_version="$$(sed -n 's/^ARG REBAR3_VERSION=//p' Dockerfile.test)"; \
	pinned_sha256="$$(sed -n 's/^ARG REBAR3_SHA256=//p' Dockerfile.test)"; \
	attested_sha256="$${ATTESTED_REBAR3_SHA256:-}"; \
	if [ "$$pinned_version" != "$$REBAR3_VERSION" ] || \
		! printf '%s\n' "$$attested_sha256" | grep -Eq '^[0-9a-f]{64}$$' || \
		[ "$$pinned_sha256" != "$$attested_sha256" ]; then \
		echo "ERROR: Dockerfile.test rebar3 pin differs from the attested release." >&2; \
		exit 1; \
	fi; \
	printf 'Verified Dockerfile.test rebar3 %s (%s)\n' "$$pinned_version" "$$pinned_sha256"

local-compile:
	$(REBAR3) compile

local-test: check-emacs-locks local-eunit local-runtime-smoke local-dialyzer
	rm -f _build/test/cover/ct.coverdata
	$(REBAR3) cover

local-eunit:
	$(REBAR3) eunit --sys_config conf/moirai-test.config

local-dialyzer:
	$(REBAR3) dialyzer

local-shell:
	$(REBAR3) shell

local-runtime-smoke:
	@sh scripts/purge-zombie-deps
	$(REBAR3) compile
	@ERL_LIBS="$(RUNTIME_ERL_LIBS)" erl -noshell \
		-eval 'case application:ensure_all_started(moirai) of {ok, _} -> case whereis(openrouter_client) of Pid when is_pid(Pid) -> io:format("runtime smoke: ok~n"), halt(0); undefined -> io:format(standard_error, "openrouter_client not started~n", []), halt(1) end; {error, Reason} -> io:format(standard_error, "moirai start failed: ~p~n", [Reason]), halt(1) end.'

local-demo:
	@sh scripts/purge-zombie-deps
	$(REBAR3) compile
	@ERL_LIBS="$(RUNTIME_ERL_LIBS)" erl -noshell \
		-eval "case application:ensure_all_started(moirai) of {ok, _} -> case user_drv:start_shell(#{initial_shell => {moirai, spawn_shell, []}}) of ok -> Group = user_drv:whereis_group(), Ref = monitor(process, Group), receive {'DOWN', Ref, process, Group, normal} -> halt(0); {'DOWN', Ref, process, Group, ExitReason} -> io:format(standard_error, \"moirai shell exited: ~tp~n\", [ExitReason]), halt(1) end; {error, Reason} -> io:format(standard_error, \"moirai shell failed: ~p~n\", [Reason]), halt(1) end; {error, Reason} -> io:format(standard_error, \"moirai start failed: ~p~n\", [Reason]), halt(1) end."

clean:
	rm -rf _build $(CHECKOUTS_OVERRIDE)
