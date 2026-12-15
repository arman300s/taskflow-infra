# TaskFlow - one command to build, test or destroy the whole project.
#   make up       servers (OpenTofu) + full setup and smoke tests (Ansible)
#   make test     smoke tests only
#   make down     destroy all servers and the network (the backup bucket stays)
#   make rebuild  down + up  (the demo: from nothing to a working project)
#   make image    build and publish the container image to Docker Hub
# Final - releases and recovery (RUNBOOK.md):
#   make deploy   release the current commit of the API (health check + automatic rollback)
#   make rollback back to the previous release (RELEASE=v1.1.0-abc1234 for a given one)
#   make releases list the releases on the server
#   make backup   back up the data to the OCI bucket now
#   make restore  restore the newest backup where data is missing (FORCE=1 overwrites)
#   make recover  re-create lost servers, set them up, restore the data, test

# tools installed in ~/.local/opt/bin (OpenTofu binary, Ansible virtualenv)
export PATH := $(HOME)/.local/opt/bin:$(PATH)

DOCKERHUB_USER ?= armanj8543foiun
IMAGE          := $(DOCKERHUB_USER)/taskflow-status
IMAGE_TAG      ?= 1.0.0

.PHONY: up infra config test down rebuild image plan deploy rollback releases backup restore recover

up: infra config

plan:
	cd tofu && tofu init -input=false >/dev/null && tofu plan

infra:
	cd tofu && tofu init -input=false >/dev/null && ./apply_retry.sh
	@rm -f ~/.ssh/known_hosts_taskflow   # new servers have new SSH host keys

config:
	cd ansible && ansible-playbook site.yml

test:
	cd ansible && ansible-playbook smoke.yml

# servers and network only - the backup bucket (and its links) survive, so a rebuild can restore the data
down:
	cd tofu && tofu destroy -auto-approve -exclude=oci_objectstorage_bucket.backups

rebuild: down up

image:
	@# multi-platform builds need a BuildKit builder in a container (not the default 'docker' driver)
	docker buildx inspect taskflow-builder >/dev/null 2>&1 || \
	  docker buildx create --name taskflow-builder --driver docker-container
	docker buildx build --builder taskflow-builder --platform linux/arm64,linux/amd64 \
	  -t $(IMAGE):$(IMAGE_TAG) -t $(IMAGE):latest --push status-app

# ---------- final: releases (the same script as the GitHub pipeline) and recovery
deploy:
	scripts/release.sh deploy

rollback:
	scripts/release.sh rollback $(RELEASE)

releases:
	scripts/release.sh list

backup:
	cd ansible && ansible 'db:app' -b -m command -a '/usr/local/bin/taskflow-backup.sh {{ tf_role }}'

restore:
	cd ansible && ansible-playbook restore.yml $(if $(FORCE),-e force=true)

# A server died or was deleted: OpenTofu creates only what is missing (same private IPs),
# Ansible sets it up, the data comes back from the bucket, then the smoke tests.
# Smoke tests run last - they create a task, and restore only fills in missing data.
recover:
	cd tofu && tofu init -input=false >/dev/null && ./apply_retry.sh
	@rm -f ~/.ssh/known_hosts_taskflow
	cd ansible && ansible-playbook site.yml --skip-tags smoke
	cd ansible && ansible-playbook restore.yml
	cd ansible && ansible-playbook smoke.yml
	@git diff --quiet ansible/inventory/hosts.yml || \
	  echo ">> new server address: commit and push ansible/inventory/hosts.yml - the pipeline and the uptime check read it"
