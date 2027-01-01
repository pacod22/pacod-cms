# pacod-cms -- `make` lists the targets. docs/RUNNING.md is the guide: dev, stage and prod, first
# start, demo content, verifying.
#
#   make init            once per machine: .env with ENV and fresh secrets (see `make help`)
#   make up              start this machine's environment
#
# Settings come from three files, the later winning:
#   env/<ENV>.env   the environment's shape -- profile, Caddyfile, ports, paths (tracked, no secrets)
#   .env            this machine: ENV=dev|stage|prod, its hosts and its secrets (git-ignored)
#   .env-local      optional overrides (git-ignored)
# A command-line assignment beats all three: `make up HTTP_PORT=8100`. `HTTP_PORT=8100 make up`
# does not: an included file beats the environment.

SHELL := /bin/bash
.DEFAULT_GOAL := help
comma := ,

# ---- settings -------------------------------------------------------------------------------------
# .env first to learn ENV, then the preset, then .env again so this machine's values win.
-include .env
-include .env-local
# From .env or the command line only: a shell's own ENV (sh and ksh read a startup file from it) is
# not this one.
ifneq ($(filter environment default undefined,$(origin ENV)),)
ENV := dev
endif
ifeq ($(filter $(ENV),dev stage prod),)
$(error ENV is "$(ENV)"; it must be dev, stage or prod)
endif
include env/$(ENV).env
-include .env
-include .env-local

# The addresses browsers use, derived from the hosts unless .env names them: https and no port on
# stage and prod, http://<host>:$(HTTP_PORT) on dev. pacod-id registers them exactly.
ifeq ($(PUBLIC_SCHEME),https)
PUBLIC_PORT := $(HTTPS_PORT)
PORT_SUFFIX := $(if $(filter 443,$(HTTPS_PORT)),,:$(HTTPS_PORT))
else
PUBLIC_PORT := $(HTTP_PORT)
PORT_SUFFIX := $(if $(filter 80,$(HTTP_PORT)),,:$(HTTP_PORT))
endif
STUDIO_ORIGIN ?= $(PUBLIC_SCHEME)://$(STUDIO_HOST)$(PORT_SUFFIX)
ID_ISSUER ?= $(PUBLIC_SCHEME)://$(ID_HOST)$(PORT_SUFFIX)
# The addresses of cms's two Caddy sites (platform/caddy/cms.caddy): https:// alone on stage and
# prod, HTTP redirected to it; plain HTTP beside HTTPS from the local CA on dev, where the published
# HTTP port is the way in.
ifeq ($(PUBLIC_SCHEME),https)
CMS_STUDIO_SITE ?= https://$(STUDIO_HOST)
CMS_PUBLIC_SITE ?= https://
else
CMS_STUDIO_SITE ?= http://$(STUDIO_HOST)$(comma) https://$(STUDIO_HOST)
CMS_PUBLIC_SITE ?= http://$(comma) https://
endif
# The website the site-scoped targets act on: SITE=<id> (dev and stage: demo). Without a site domain
# (production may leave it blank) name its host: SITE_HOST=www.example.org.
SITE_HOST ?= $(if $(and $(SITE),$(PACOD_SITE_DOMAIN)),$(SITE).$(PACOD_SITE_DOMAIN))
SITE_URL = $(PUBLIC_SCHEME)://$(SITE_HOST)$(PORT_SUFFIX)
# Where the probes connect. Change it when something else owns the loopback port -- an
# `ssh -L 8000:…` tunnel beats Docker's binding: make smoke SMOKE_HOST=$$(ipconfig getifaddr en0)
SMOKE_HOST ?= localhost
PACOD_ID_SRC ?= ../pacod-id
PACOD_ID_IMAGE ?= pacod-id:dev
PACOD_GW_SRC ?= ../pacod-gw
PACOD_GW_LITE_IMAGE ?= pacod-gw-lite:dev
PACOD_GW_MOCK_IMAGE ?= pacod-gw-mock:dev
# The Node that runs the provisioner script when this machine has none on its PATH (make id-provisioner).
NODE_IMAGE ?= node:24.21.0-alpine3.24@sha256:ebfe2f90462722a7a4de65e91990e97fe0d401c70e0e762c5b53302f905ec1c1
# make audit's scanner.
OSV_IMAGE ?= ghcr.io/google/osv-scanner:v2.8.1@sha256:d643fe87a1690564aad3675d994a2b602b03ac8284f54ee832b2222d0c0c2612
JAVA_HOME ?= $(shell /usr/libexec/java_home -v 25 2>/dev/null || echo /Library/Java/JavaVirtualMachines/jdk-25.jdk/Contents/Home)
MVN := JAVA_HOME=$(JAVA_HOME) PATH=$(JAVA_HOME)/bin:$$PATH ./mvnw

# Every value goes to the scripts and to compose -- whose shell environment beats its env files, so
# the values compose sees are make's. Except the secrets, which make never needs: compose reads
# those from the files itself, as it parses them.
export
unexport ENV MONGO_ROOT_PASSWORD MONGO_PASSWORD PID_PG_SUPERUSER_PASSWORD PID_DB_PASSWORD PID_KEK \
	PID_TOKEN_PEPPER CMS_ID_STUDIO_SECRET CMS_ID_SERVICE_SECRET ID_ADMIN_PASSWORD PACOD_PREVIEW_SECRET \
	METRICS_VISITOR_SALT PACOD_GW_API_KEY PACOD_ID_PROVISIONER_TOKEN PACOD_BROKER_TOKEN PID_SMTP_USERNAME \
	PID_SMTP_PASSWORD
# The helpers below are make functions: exported, they would be expanded -- and fire -- on every recipe.
unexport confirm need STUDIO_CLI MONGO_ROOT MVN comma RESTART_STUDIO NODE
PACOD_ENV := $(ENV)
# PROXY_MODE=bundled (the default): cms's own services (docker-compose.yml, the app file) and its
# copies of the shared components (docker-compose.standalone.yml) -- its Caddy, pacod-id and
# PostgreSQL -- on the shared network pacod-net. PROXY_MODE=external: the app file only, joined to
# a Caddy that already runs on this host (docker-compose.external.yml, CADDY_NETWORK), signing in
# through a pacod-id that already runs (ID_ISSUER, PACOD_ID_INTERNAL_URL); make caddy-config writes
# that Caddy's sites. docs/DEPLOYMENT.md, "Behind an existing Caddy".
PROXY_MODE ?= bundled
ifeq ($(PROXY_MODE),bundled)
COMPOSE_FILES := -f docker-compose.yml -f docker-compose.standalone.yml
else ifeq ($(PROXY_MODE),external)
COMPOSE_FILES := -f docker-compose.yml -f docker-compose.external.yml
else
$(error PROXY_MODE is "$(PROXY_MODE)"; set it to bundled or external)
endif
EXTERNAL := $(filter external,$(PROXY_MODE))
# The existing Caddy, for PROXY_MODE=external: its container, its Caddyfile inside it, and the host
# folder it imports sites from (make caddy-config prints the file when that is unset).
CADDY_CONTAINER ?= caddy
CADDY_CONFIG ?= /etc/caddy/Caddyfile
CADDY_SITES_DIR ?=
COMPOSE := docker compose --env-file env/$(ENV).env --env-file .env $(if $(wildcard .env-local),--env-file .env-local) \
	$(COMPOSE_FILES)

# $(call confirm,what): refuses outside dev unless CONFIRM=<ENV> is on the command line.
confirm = $(if $(filter dev,$(ENV)),,$(if $(filter $(ENV),$(CONFIRM)),,$(error $(1) on $(ENV): repeat with CONFIRM=$(ENV))))
# $(call need,VAR,hint): refuses an empty setting.
need = $(if $($(1)),,$(error $(1) is not set$(if $(2),: $(2))))
# A studio run without a web server, bootstrap, pacod-id or jobs, against the stack's MongoDB. Its log
# is the terminal: its file stays inside the throwaway container, never beside the running studio's
# cms-studio.log, which two processes would roll over each other. SEED_DIR, a folder on this machine
# holding a seed.json and the files it names, is mounted read-only at /seed; the image runs as `app`,
# so its files must be readable by everyone.
STUDIO_CLI = $(COMPOSE) run --rm --no-deps -T $(if $(SEED_DIR),-v "$(abspath $(SEED_DIR)):/seed:ro") cms-studio \
	--spring.main.web-application-type=none \
	--pacod.bootstrap.enabled=false --pacod.id.enabled=false --pacod.jobs.runner.enabled=false \
	--pacod.broker.announce=false \
	--logging.level.root=WARN --logging.level.io.pacod.cms.studio.site=INFO --app.log.dir=/tmp/logs
# $(call MONGO_ROOT,exec-flags,tool): mongosh or mongorestore inside the cms-mongo container, as
# the root account compose gave it -- the passwords never pass through make.
MONGO_ROOT = $(COMPOSE) exec $(1) cms-mongo sh -c '$(2) -u "$$MONGO_INITDB_ROOT_USERNAME" -p "$$MONGO_INITDB_ROOT_PASSWORD" --authenticationDatabase admin "$$@"' --

.PHONY: help
help:
	@awk 'BEGIN { FS = ":.*## " } \
		/^##@/ { printf "\n\033[1m%s\033[0m\n", substr($$0, 5) } \
		/^[a-zA-Z0-9%_-]+:.*## / { printf "  \033[36m%-21s\033[0m %s\n", $$1, $$2 }' $(MAKEFILE_LIST)
	@echo
	@echo "This machine: ENV=$(ENV)$(if $(wildcard .env),, (no .env yet: make init))   studio $(STUDIO_ORIGIN)"

##@ Start
.PHONY: init up down status
init: ## Write .env, or add the secrets it lacks. Stage/prod: ENV=… STUDIO_HOST=… ID_HOST=… SITE_DOMAIN=… EMAIL=…
	@./scripts/init-env.sh $(ENV) $(foreach v,STUDIO_HOST ID_HOST SITE_DOMAIN EMAIL,$(if $(filter command line,$(origin $(v))),$(v)=$($(v))))

up: check network $(if $(EXTERNAL),,images) ## Check, build and start the stack, wait until it answers, print its addresses
	@echo "Starting ENV=$(ENV)$(if $(EXTERNAL), behind the Caddy on $(CADDY_NETWORK))"
	@# --remove-orphans: a renamed or removed service's old container would keep holding its
	@# published ports. Caddy needs no restart when the applications are recreated.
	$(COMPOSE) up -d --build --remove-orphans $(if $(EXTERNAL),--wait)
ifeq ($(PROXY_MODE),external)
	@# The existing Caddy serves cms only once it has cms's sites: make caddy-config caddy-reload.
	@# The pacod-id is someone else's too, so no provisioner is made in it (PACOD_ORG_CREATION).
	@echo "up. The existing Caddy needs cms's sites once: make caddy-config caddy-reload"
else
	@$(MAKE) --no-print-directory wait
	@# Self-service organisations need the studio's provisioner in pacod-id, which can only be made
	@# once pacod-id answers. Made once; afterwards this only checks it still exists.
	@$(MAKE) --no-print-directory id-provisioner
endif
	@$(MAKE) --no-print-directory urls

down: ## Stop the stack; the data stays
	@echo "Stopping ENV=$(ENV)"
	@# --remove-orphans: also the containers of renamed services (mongo, id-postgres, caddy, ...).
	$(COMPOSE) down --remove-orphans

status: ## The environment, its containers and its addresses
	@echo "ENV=$(ENV)  (env/$(ENV).env, .env$(if $(wildcard .env-local),$(comma) .env-local))"
	@$(COMPOSE) ps --format 'table {{.Service}}\t{{.Status}}\t{{.Ports}}'
	@$(MAKE) --no-print-directory urls

##@ Content
.PHONY: site-create seed seed-articles seed-check reseed-pages reseed-pages-restore restore mongo
# $(seed-dir-check): refuses a SEED_DIR without a seed.json before a container is started for it.
seed-dir-check = $(if $(SEED_DIR),@test -f "$(SEED_DIR)/seed.json" || { echo 'SEED_DIR=$(SEED_DIR) holds no seed.json'; exit 2; })

site-create: ## Create a website: SLUG=acme NAME="Acme News" HOSTS=acme.localhost [LANGUAGE= ORG=org_… TEMPLATE=minimal DEMO=1|space | SEED_DIR=<folder>]
	@test -n "$(SLUG)" -a -n "$(HOSTS)" || { echo 'usage: make site-create SLUG=acme NAME="Acme News" HOSTS=acme.example.net[,www.acme.example.net] [LANGUAGE=en] [ORG=org_…] [TEMPLATE=minimal] [DEMO=1|space | SEED_DIR=<folder>]'; exit 2; }
	$(seed-dir-check)
	$(STUDIO_CLI) --create-site --site-id="$(SLUG)" --site-name="$(or $(NAME),$(SLUG))" --hosts="$(HOSTS)" \
		--language="$(or $(LANGUAGE),en)" $(if $(ORG),--org-id="$(ORG)") $(if $(TEMPLATE),--template-set="$(TEMPLATE)") $(if $(DEMO),--demo="$(DEMO)") $(if $(SEED_DIR),--seed-dir=/seed)

seed: ## Give a website the demo content (SITE=<id>; dev/stage: demo) [DEMO=space | SEED_DIR=<folder>] -- only one without articles
	$(call need,SITE,make seed SITE=<website id>)
	$(seed-dir-check)
	$(STUDIO_CLI) --seed-demo --site-id="$(SITE)" $(if $(DEMO),--demo="$(DEMO)") $(if $(SEED_DIR),--seed-dir=/seed)

seed-articles: ## Add a seed's new articles to a live website, nothing else: SITE=<id> SEED_DIR=<folder> ARTICLES=14,15,16 [APPLY=1]; a dry run without APPLY
	$(call need,SITE,make seed-articles SITE=<website id> SEED_DIR=<folder> ARTICLES=<numbers>)
	$(call need,SEED_DIR,make seed-articles SITE=<website id> SEED_DIR=<folder> ARTICLES=<numbers>)
	$(call need,ARTICLES,make seed-articles SITE=<website id> SEED_DIR=<folder> ARTICLES=<numbers>)
	$(seed-dir-check)
	$(STUDIO_CLI) --seed-articles --site-id="$(SITE)" --seed-dir=/seed --articles="$(ARTICLES)" $(if $(APPLY),--apply)

seed-check: ## Check a seed folder without writing anything: SEED_DIR=<folder> [LANGUAGE=en]
	$(call need,SEED_DIR,make seed-check SEED_DIR=<folder holding seed.json>)
	$(seed-dir-check)
	$(STUDIO_CLI) --seed-check --seed-dir=/seed --language="$(or $(LANGUAGE),en)"

reseed-pages: ## Rebuild a website's standing pages from the seed (SITE=<id>); reports unless APPLY=1
	$(call need,SITE,make reseed-pages SITE=<website id>)
	$(if $(APPLY),$(call confirm,dropping the website's pages))
	@./scripts/reseed-pages.sh $(if $(APPLY),--apply)

reseed-pages-restore: ## Put a reseed-pages backup back: SITE=<id> FILE=.data/backup/pages/<id>-page-<stamp>.json
	@test -n "$(FILE)" || { echo "usage: make reseed-pages-restore SITE=<id> FILE=.data/backup/pages/<id>-page-<stamp>.json"; \
		ls -1t .data/backup/pages/*.json 2>/dev/null | head -5 | sed 's/^/  /'; exit 2; }
	@./scripts/reseed-pages.sh --restore "$(FILE)"

# DUMP is a directory under MONGO_BACKUP_DIR -- the only host folder the cms-mongo container sees, at
# /data/backup -- containing mongodump's <db>/ folder. FROM_DB renames a dump of another database
# into TO_DB (the control plane by default, site_<id> for a website). --drop drops only the
# collections the dump carries; EXCLUDE="siteVisitor crawlerVisit" leaves some out.
restore: ## Restore a mongodump: DUMP=<dir under MONGO_BACKUP_DIR> [FROM_DB= TO_DB= EXCLUDE=]; reports unless APPLY=1
	@test -n "$(DUMP)" || { echo "usage: make restore DUMP=<dir under $(MONGO_BACKUP_DIR)> [FROM_DB=<db>] [TO_DB=<db>] [EXCLUDE=\"siteVisitor crawlerVisit\"] [APPLY=1]"; exit 2; }
	@test -d "$(MONGO_BACKUP_DIR)/$(DUMP)" || { echo "no such dump: $(MONGO_BACKUP_DIR)/$(DUMP)"; exit 1; }
	$(if $(APPLY),$(call confirm,restoring over the database))
	@echo "$(if $(APPLY),APPLYING to,Dry run against) '$(or $(TO_DB),$(or $(MONGO_DATABASE),pacod_cms))'$(if $(APPLY),; the dump's collections are dropped first,; nothing is written -- APPLY=1 to execute)."
	$(call MONGO_ROOT,-T,mongorestore) --drop $(if $(APPLY),,--dryRun --verbose) \
		$(if $(FROM_DB),--nsFrom "$(FROM_DB).*" --nsTo "$(or $(TO_DB),$(or $(MONGO_DATABASE),pacod_cms)).*") \
		$(foreach c,$(EXCLUDE),--nsExclude "*.$(c)") "/data/backup/$(DUMP)"
	@$(if $(APPLY),echo "Restored. The site caches for a minute: make restart and then make smoke.",true)

mongo: ## mongosh on the control plane; SITE=<id> on the command line: that website's database
	$(call MONGO_ROOT,,mongosh) "$(if $(filter command line,$(origin SITE)),site_$(SITE),$(or $(MONGO_DATABASE),pacod_cms))"

##@ Verify
.PHONY: check smoke smoke-tls e2e e2e-signin e2e-portal
check: ## Is this machine ready for ENV? .env, hosts, ports, mail, certificate pair, compose (run by up)
	@./scripts/check.sh $(ENV)

smoke: ## Every main route through Caddy, by host: expected codes and redirects; fails on a mismatch
	@./scripts/smoke.sh

smoke-tls: ## Each host's certificate over HTTPS, and whether it verifies
	@./scripts/smoke.sh certs

e2e: e2e-signin e2e-portal ## Sign-in and the portal end to end (dev, stage: needs mailpit; writes accounts)

e2e-signin: e2e-allowed
	node scripts/e2e-signin.mjs "$(CURDIR)" "$(STUDIO_ORIGIN)" "$(ID_ISSUER)" "http://localhost:$(MAILPIT_PORT)" "http://localhost:$(MGMT_PORT)"

e2e-portal: e2e-allowed
	node scripts/e2e-portal.mjs "$(CURDIR)" "$(STUDIO_ORIGIN)" "$(ID_ISSUER)" "http://localhost:$(MAILPIT_PORT)" \
		"$(PACOD_SITE_DOMAIN)" "$(if $(filter https,$(PUBLIC_SCHEME)),http://localhost:$(WEB_PORT),http://localhost:$(HTTP_PORT))"

.PHONY: e2e-allowed
e2e-allowed:
	@test "$(ENV)" != prod || { echo "e2e creates accounts and reads their mail in mailpit: not in production"; exit 1; }
	@case ",$(COMPOSE_PROFILES)," in *,mailpit,*) ;; *) echo "e2e reads pacod-id's mail in mailpit, which this ENV does not run"; exit 1;; esac
	@test -z "$(PID_SMTP_HOST)" -o "$(PID_SMTP_HOST)" = pacod-mailpit || { echo "PID_SMTP_HOST=$(PID_SMTP_HOST): mail goes to a relay, not pacod-mailpit"; exit 1; }

##@ Operate
.PHONY: restart logs caddy-reload caddy-config destroy
restart: ## Rebuild and recreate cms-site and cms-studio; MongoDB, pacod-id and Caddy keep running
	$(COMPOSE) up -d --build --remove-orphans --no-deps cms-site cms-studio
	@$(MAKE) --no-print-directory wait

logs: ## Follow every log; logs-<service> follows one (cms-site, cms-studio, pacod-id, pacod-caddy, cms-mongo, …)
	$(COMPOSE) logs -f --tail 100

logs-%:
	$(COMPOSE) logs -f --tail 200 $*

shell-%:
	$(COMPOSE) exec $* sh

caddy-reload: ## Check the Caddyfile, then recreate Caddy: after a host, Caddyfile or certificate-pair change
ifeq ($(PROXY_MODE),external)
	@# Someone else's Caddy: validated where it runs, then reloaded -- or, where its admin API is off
	@# and with RESTART=1, restarted, which interrupts every site it serves for a moment.
	docker exec $(CADDY_CONTAINER) caddy validate --config $(CADDY_CONFIG) --adapter caddyfile
	$(if $(RESTART),docker restart $(CADDY_CONTAINER),docker exec $(CADDY_CONTAINER) caddy reload --config $(CADDY_CONFIG) --adapter caddyfile \
		|| { echo "caddy reload failed (is its admin API off?): make caddy-reload RESTART=1 restarts $(CADDY_CONTAINER)"; exit 1; })
else
	@# Validated in a one-off container first, so a broken file never takes the front door down;
	@# then recreated, because Caddy reads {$$VAR}s when it parses the file.
	$(COMPOSE) run --rm --no-deps -T pacod-caddy caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile
	$(COMPOSE) up -d --force-recreate --no-deps pacod-caddy
endif

caddy-config: ## PROXY_MODE=external: cms's sites for the existing Caddy, into CADDY_SITES_DIR (printed when unset)
	$(if $(EXTERNAL),,$(error caddy-config is for PROXY_MODE=external; cms's own Caddy reads platform/caddy/cms.caddy))
	@./scripts/caddy-config.sh $(if $(CADDY_SITES_DIR),"$(CADDY_SITES_DIR)/pacod-cms.caddy")

destroy: ## Stop and DELETE every volume: content, accounts, certificates. Outside dev: CONFIRM=<ENV>
	$(call confirm,deleting every volume)
	@echo "Deleting ENV=$(ENV)'s volumes: MongoDB$(if $(findstring /,$(MONGO_DATA_DIR)), (not $(MONGO_DATA_DIR): a host folder; delete it yourself)), pacod-id's accounts, Caddy's certificates"
	$(COMPOSE) down -v

##@ Build and test
.PHONY: build test verify it brand-check deploy-check start-check audit clean
build: ## Compile and package every module (no tests)
	$(MVN) clean install -Dmaven.test.skip

test: ## Unit tests
	$(MVN) clean test

verify: brand-check ## Brand check, then the full build with unit tests -- before every commit
	$(MVN) clean verify

it: ## Integration tests (*IT) against a MongoDB container -- needs Docker
	$(MVN) verify -Pit

brand-check: ## Refuse any file carrying a word from a private deny-list (.local/brand-tokens.txt; skipped without it)
	@./scripts/brand-check.sh

deploy-check: ## Workflows, scripts, compose files for every ENV, Caddyfiles -- needs Docker, reads no .env
	@./scripts/deploy-check.sh

# Without pacod-id, so it needs no other repository: the studio is healthy before pacod-id answers
# (its screens are 503 meanwhile). A demo website's articles are written last, so /article/1 says
# that all of its content arrived. Signing in is make e2e's.
START_CHECK_HOSTS := demo.localhost minimal.localhost space.localhost
start-check: network ## Both images build, run unprivileged, start on MongoDB and serve the demo websites (dev, after make init)
	@test "$(ENV)" = dev || { echo "start-check asks for the demo websites at their dev hosts: ENV=dev only"; exit 1; }
	$(COMPOSE) up -d --build --wait cms-mongo cms-site cms-studio
	@for name in cms-site cms-studio; do \
		user=$$(docker inspect -f '{{.Config.User}}' $$name) || exit 1; \
		case "$$user" in ""|0|0:*|root|root:*) echo "$$name runs as root" >&2; exit 1;; esac; \
		echo "$$name runs as $$user"; \
	done
	@for host in $(START_CHECK_HOSTS); do \
		curl -fsS -o /dev/null --retry 60 --retry-delay 2 --retry-all-errors --max-time 20 \
			-H "Host: $$host" "http://localhost:$(WEB_PORT)/article/1" || { echo "$$host has no demo content"; exit 1; }; \
		echo "$$host serves its demo content"; \
	done

# Maven has no lock file, so the list is what Maven resolves: every library the two applications
# ship, transitive ones included, the tests' left out. The vendored TinyMCE and Prism are not on it
# (their VENDORED.md names the version).
audit: ## Published advisories (OSV) against the libraries both applications ship -- needs Docker
	$(MVN) -q org.cyclonedx:cyclonedx-maven-plugin:makeAggregateBom -DincludeTestScope=false -DoutputFormat=json
	docker run --rm -v "$(CURDIR)/target/bom.json:/bom.json:ro" $(OSV_IMAGE) scan source -L /bom.json

clean: ## Remove Maven's build output
	$(MVN) clean

##@ Helpers (run by init and up; by hand rarely)
.PHONY: network images id-provisioner dev-cert keystore wait urls restart-studio
# pacod-admin-net carries the listeners only servers reach (pacod-id's internal one) and must be
# internal, with no route out; compose never checks that, so this does.
network: ## Create the shared Docker networks pacod-net and pacod-admin-net, if missing
	@docker network inspect pacod-net >/dev/null 2>&1 || docker network create pacod-net >/dev/null
	@docker network inspect pacod-admin-net >/dev/null 2>&1 || docker network create --internal pacod-admin-net >/dev/null
	@test "$$(docker network inspect -f '{{.Internal}}' pacod-admin-net)" = true || \
		{ echo "pacod-admin-net is not internal: remove it (docker network rm pacod-admin-net) and run make network" >&2; exit 1; }

images: ## Build pacod-id's image (and the mock gateway's, dev/stage) from their sources, if missing
	@docker image inspect "$(PACOD_ID_IMAGE)" >/dev/null 2>&1 || { \
		test -f "$(PACOD_ID_SRC)/deploy/docker/pacod-id.Dockerfile" \
			|| { echo "no image $(PACOD_ID_IMAGE) and no pacod-id sources at PACOD_ID_SRC=$(PACOD_ID_SRC)"; exit 1; }; \
		echo "building $(PACOD_ID_IMAGE) from $(PACOD_ID_SRC) -- a Rust build, slow the first time"; \
		docker build -f "$(PACOD_ID_SRC)/deploy/docker/pacod-id.Dockerfile" --target pacod-id -t "$(PACOD_ID_IMAGE)" "$(PACOD_ID_SRC)"; }
	@case ",$(COMPOSE_PROFILES)," in *,dev-gateway,*) ;; *) exit 0;; esac; \
	for pair in "$(PACOD_GW_LITE_IMAGE):lite" "$(PACOD_GW_MOCK_IMAGE):mock"; do \
		image=$${pair%:*}; target=$${pair##*:}; \
		docker image inspect "$$image" >/dev/null 2>&1 && continue; \
		test -f "$(PACOD_GW_SRC)/deploy/docker/rust.Dockerfile" \
			|| { echo "no image $$image and no pacod-gw sources at PACOD_GW_SRC=$(PACOD_GW_SRC)"; exit 1; }; \
		echo "building $$image from $(PACOD_GW_SRC) -- a Rust build, slow the first time"; \
		docker build -f "$(PACOD_GW_SRC)/deploy/docker/rust.Dockerfile" --target "$$target" -t "$$image" "$(PACOD_GW_SRC)" || exit 1; \
	done

# $(MAKE) behind a variable: named directly, make would run this line -- node included -- even
# under `make -n`.
RESTART_STUDIO = $(MAKE) --no-print-directory restart-studio
# This machine's Node, else -- none on make's PATH (nvm puts it there in an interactive shell only)
# -- NODE_IMAGE's, on the checkout at its own path and as this user, so the token's file stays
# theirs. Its sign-in reaches pacod-id through this machine's Caddy (host-gateway), as from here;
# behind an existing Caddy, wherever ID_ISSUER's name resolves.
NODE = $(if $(shell command -v node),node,docker run --rm --user $$(id -u):$$(id -g) -v "$(CURDIR):$(CURDIR)" \
	-w "$(CURDIR)" $(if $(EXTERNAL),,--add-host "$(ID_HOST):host-gateway") $(NODE_IMAGE) node)
id-provisioner: ## The studio's provisioner account in pacod-id (ROTATE=1: a new token); recreates the studio when it writes one
	@# A cms-studio of another compose project (pacod-stack's) signs in through that stack's pacod-id,
	@# whose admin is not this checkout's ID_ADMIN_*, and reads its token from that stack's files.
	@project=$$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' cms-studio 2>/dev/null); \
	own=$$(echo "$(or $(COMPOSE_PROJECT_NAME),$(notdir $(CURDIR)))" | tr A-Z a-z); \
	if [ -n "$$project" ] && [ "$$project" != "$$own" ]; then \
		echo "id-provisioner: cms-studio runs in the $$project stack, not this checkout's:" \
			"$$( [ "$$project" = pacod-stack ] && echo 'make bootstrap in pacod-stack makes its provisioner' \
				|| echo "make its provisioner from $$project's own checkout")" >&2; \
		exit 1; \
	fi
	@out=$$($(NODE) scripts/id-provisioner.mjs "$(CURDIR)" "$(ID_ISSUER)" "$(STUDIO_ORIGIN)" $(if $(ROTATE),rotate)) || exit 1; \
	if [ -n "$$out" ]; then echo "$$out"; $(RESTART_STUDIO); fi

dev-cert: ## A self-signed certificate pair, to try SSL_CERT_FILE/SSL_KEY_FILE locally (docker/caddy/tls/)
	@./scripts/generate-dev-cert.sh

keystore: ## A self-signed keystore for TLS inside the JVM (config/keystore.p12)
	JAVA_HOME=$(JAVA_HOME) ./scripts/generate-dev-keystore.sh

restart-studio:
	$(COMPOSE) up -d --no-deps cms-studio
	@$(MAKE) --no-print-directory wait

# Until the studio answers through Caddy, and the website too where one is named: the studio
# creates the demo websites on a first start.
wait:
	@echo "waiting for $(STUDIO_ORIGIN)$(if $(SITE_HOST), and $(SITE_URL)) ..."
	@for i in $$(seq 1 120); do \
		if curl -fsS -o /dev/null $(if $(filter dev,$(ENV)),-k) --connect-to '$(STUDIO_HOST):$(PUBLIC_PORT):$(SMOKE_HOST):$(PUBLIC_PORT)' '$(STUDIO_ORIGIN)/mgmt/login' 2>/dev/null \
		   $(if $(SITE_HOST),&& curl -fsS -o /dev/null $(if $(filter dev,$(ENV)),-k) --connect-to '$(SITE_HOST):$(PUBLIC_PORT):$(SMOKE_HOST):$(PUBLIC_PORT)' '$(SITE_URL)/' 2>/dev/null); then \
			echo "up."; exit 0; \
		fi; \
		sleep 2; \
	done; \
	echo "no answer after four minutes: make logs-cms-studio, make logs-pacod-caddy"; exit 1

urls:
	@echo
	@echo "  studio    $(STUDIO_ORIGIN)/   (sign in as $(or $(ID_ADMIN_EMAIL),admin@pacod-cms.test); its password is ID_ADMIN_PASSWORD in $(if $(shell grep -s '^ID_ADMIN_PASSWORD=' .env-local),.env-local,.env))"
	@echo "  sign-in   $(ID_ISSUER)/"
	@$(if $(SITE_HOST),echo "  website   $(SITE_URL)/",true)
	@$(if $(findstring mailpit,$(COMPOSE_PROFILES)),echo "  mail      http://localhost:$(MAILPIT_PORT)/$(if $(filter dev,$(ENV)),,   (from elsewhere: ssh -L $(MAILPIT_PORT):localhost:$(MAILPIT_PORT) <server>))",true)
	@echo "  direct    cms-site :$(WEB_PORT), cms-studio :$(MGMT_PORT), cms-mongo :$(MONGO_PORT)$(if $(PUBLISH_IP), (on $(PUBLISH_IP) only))"
