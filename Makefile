CLUSTER ?= orderflow
NAMESPACE ?= orderflow
IMAGE_PREFIX ?= orderflow
IMAGE_TAG ?= dev

.PHONY: help lint template up proof down

help:
	@echo "make lint      lint the chart and validate the rendered manifests"
	@echo "make template  render the chart to stdout"
	@echo "make up        build images, create the kind cluster, install the platform"
	@echo "make proof     full proof run (cluster, deploy, HPA, failure, recovery)"
	@echo "make down      delete the kind cluster"

lint:
	helm lint chart/orderflow
	helm template orderflow chart/orderflow --namespace $(NAMESPACE) > /tmp/orderflow-rendered.yaml
	kubeconform -strict -summary -ignore-missing-schemas -kubernetes-version 1.33.0 /tmp/orderflow-rendered.yaml

template:
	helm template orderflow chart/orderflow --namespace $(NAMESPACE)

up:
	CLUSTER_NAME=$(CLUSTER) NAMESPACE=$(NAMESPACE) IMAGE_PREFIX=$(IMAGE_PREFIX) IMAGE_TAG=$(IMAGE_TAG) ./scripts/up.sh

proof:
	CLUSTER_NAME=$(CLUSTER) NAMESPACE=$(NAMESPACE) IMAGE_PREFIX=$(IMAGE_PREFIX) IMAGE_TAG=$(IMAGE_TAG) ./scripts/proof.sh

down:
	CLUSTER_NAME=$(CLUSTER) ./scripts/down.sh
