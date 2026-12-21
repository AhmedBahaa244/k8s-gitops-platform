CLUSTER ?= orderflow
NAMESPACE ?= orderflow
IMAGE_PREFIX ?= orderflow
IMAGE_TAG ?= dev

.PHONY: help lint template apply secret up proof gitops-proof monitoring-proof durability-proof down

help:
	@echo "make lint      helm lint plus schema validation of the rendered chart"
	@echo "make template  render the chart with the kind values"
	@echo "make apply     helm upgrade --install into the current context"
	@echo "make secret    create or rotate the database Secret (never committed)"
	@echo "make up        build images, create the kind cluster, install add-ons, install the chart"
	@echo "make proof     the full proof run: deploy, break things, assert the recovery"
	@echo "make gitops-proof  install ArgoCD, let it deploy, then delete a resource by hand"
	@echo "make monitoring-proof  install Prometheus, Grafana and Alertmanager, then fire an alert"
	@echo "make durability-proof  issue a TLS certificate and prove an off-cluster backup restores"
	@echo "make down      delete the kind cluster"

lint:
	helm lint chart/orderflow --strict
	helm template orderflow chart/orderflow --namespace $(NAMESPACE) -f chart/orderflow/values-kind.yaml > /tmp/orderflow-rendered.yaml
	kubeconform -strict -summary -kubernetes-version 1.33.0 /tmp/orderflow-rendered.yaml

template:
	helm template orderflow chart/orderflow --namespace $(NAMESPACE) -f chart/orderflow/values-kind.yaml

apply:
	kubectl apply -f platform/namespace.yaml
	NAMESPACE=$(NAMESPACE) ./scripts/create-secret.sh
	helm upgrade --install orderflow chart/orderflow --namespace $(NAMESPACE) -f chart/orderflow/values-kind.yaml

secret:
	NAMESPACE=$(NAMESPACE) ./scripts/create-secret.sh

up:
	CLUSTER_NAME=$(CLUSTER) NAMESPACE=$(NAMESPACE) IMAGE_PREFIX=$(IMAGE_PREFIX) IMAGE_TAG=$(IMAGE_TAG) ./scripts/up.sh

proof:
	CLUSTER_NAME=$(CLUSTER) NAMESPACE=$(NAMESPACE) IMAGE_PREFIX=$(IMAGE_PREFIX) IMAGE_TAG=$(IMAGE_TAG) ./scripts/proof.sh

gitops-proof:
	CLUSTER_NAME=$(CLUSTER) NAMESPACE=$(NAMESPACE) IMAGE_PREFIX=$(IMAGE_PREFIX) IMAGE_TAG=$(IMAGE_TAG) ./scripts/gitops-proof.sh

monitoring-proof:
	CLUSTER_NAME=$(CLUSTER) NAMESPACE=$(NAMESPACE) IMAGE_PREFIX=$(IMAGE_PREFIX) IMAGE_TAG=$(IMAGE_TAG) ./scripts/monitoring-proof.sh

durability-proof:
	CLUSTER_NAME=$(CLUSTER) NAMESPACE=$(NAMESPACE) IMAGE_PREFIX=$(IMAGE_PREFIX) IMAGE_TAG=$(IMAGE_TAG) ./scripts/durability-proof.sh

down:
	CLUSTER_NAME=$(CLUSTER) ./scripts/down.sh
