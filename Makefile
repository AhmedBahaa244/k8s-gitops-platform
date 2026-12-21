CLUSTER ?= orderflow
NAMESPACE ?= orderflow
IMAGE_PREFIX ?= orderflow
IMAGE_TAG ?= dev

.PHONY: help lint apply secret up proof down

help:
	@echo "make lint    validate every manifest against the Kubernetes schema"
	@echo "make apply   kubectl apply -f k8s/ (needs a cluster)"
	@echo "make secret  create or rotate the database Secret (never committed)"
	@echo "make up      build images, create the kind cluster, install add-ons, apply, wait"
	@echo "make proof   the full proof run: deploy, break things, assert the recovery"
	@echo "make down    delete the kind cluster"

lint:
	kubeconform -strict -summary -kubernetes-version 1.33.0 k8s/*.yaml

apply:
	kubectl apply -f k8s/

secret:
	NAMESPACE=$(NAMESPACE) ./scripts/create-secret.sh

up:
	CLUSTER_NAME=$(CLUSTER) NAMESPACE=$(NAMESPACE) IMAGE_PREFIX=$(IMAGE_PREFIX) IMAGE_TAG=$(IMAGE_TAG) ./scripts/up.sh

proof:
	CLUSTER_NAME=$(CLUSTER) NAMESPACE=$(NAMESPACE) IMAGE_PREFIX=$(IMAGE_PREFIX) IMAGE_TAG=$(IMAGE_TAG) ./scripts/proof.sh

down:
	CLUSTER_NAME=$(CLUSTER) ./scripts/down.sh
