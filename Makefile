SHELL := /bin/bash
.DEFAULT_GOAL := help

IMAGE_BASE ?= runtime-base
PUSH_IMAGE_BASE ?= ghcr.io/modoforge/runtime-base
FFMPEG_IMAGE ?= ffmpeg
PUSH_FFMPEG_IMAGE ?= ghcr.io/modoforge/ffmpeg
PUSH_CUDA_TOOLKIT_IMAGE ?= ghcr.io/modoforge/cuda-toolkit
TAG ?= all
PLATFORMS ?= linux/amd64
FFMPEG_PUSH_PLATFORMS ?= linux/amd64,linux/arm64
DATE_TAG ?=

DATE_TAG_ARG = $(if $(DATE_TAG),--date-tag $(DATE_TAG),)
TAG_ARG = --tag $(TAG)

.PHONY: help test all pytorch ffmpeg ffmpeg-pytorch vllm cuda-toolkit \
        push push-pytorch push-ffmpeg push-ffmpeg-pytorch push-vllm push-cuda-toolkit

help:
	@printf '%s\n' \
	  'Runtime base image targets:' \
	  '  make pytorch             Build PyTorch image(s) locally' \
	  '  make ffmpeg             Build FFmpeg locally' \
	  '  make ffmpeg-pytorch     Build FFmpeg-PyTorch image(s) locally' \
	  '  make vllm               Build upstream-derived vLLM image(s) locally' \
	  '  make cuda-toolkit       Copy CUDA toolkit manifest(s) to PUSH_CUDA_TOOLKIT_IMAGE' \
	  '  make test               Run offline script and unit tests' \
	  '  make all                Build all local image families; CUDA copy excluded' \
	  '  make push               Push/copy all five image families' \
	  '  make push-pytorch       Push PyTorch image(s)' \
	  '  make push-ffmpeg        Push FFmpeg' \
	  '  make push-ffmpeg-pytorch Push FFmpeg-PyTorch image(s)' \
	  '  make push-vllm          Push upstream-derived vLLM image(s)' \
	  '  make push-cuda-toolkit  Copy CUDA toolkit manifest(s)' \
	  '' \
	  'Variables:' \
	  '  TAG=all|<exact-tag>                 Select a matrix row' \
	  '  IMAGE_BASE=runtime-base             Local/destination repository' \
	  '  PUSH_IMAGE_BASE=ghcr.io/modoforge/runtime-base' \
	  '  FFMPEG_IMAGE=ffmpeg' \
	  '  PUSH_FFMPEG_IMAGE=ghcr.io/modoforge/ffmpeg' \
	  '  PUSH_CUDA_TOOLKIT_IMAGE=ghcr.io/modoforge/cuda-toolkit' \
	  '  PLATFORMS=linux/amd64                Local target platform' \
	  '  FFMPEG_PUSH_PLATFORMS=linux/amd64,linux/arm64' \
	  '  DATE_TAG=YYYYMMDD                    Add TAG-YYYYMMDD tags'

test:
	sh -n install.sh scripts/install-ffmpeg-deps.sh
	bash -n scripts/common.sh scripts/build-*.sh
	set -e; for test_script in tests/test-*.sh; do bash "$$test_script"; done
	python3 -B -m unittest discover -s tests -p 'test_*.py' -v

all:
	$(MAKE) ffmpeg
	$(MAKE) pytorch TAG=all
	$(MAKE) ffmpeg-pytorch TAG=all
	$(MAKE) vllm TAG=all

pytorch:
	IMAGE_BASE="$(IMAGE_BASE)" scripts/build-pytorch.sh $(TAG_ARG) --platforms "$(PLATFORMS)" $(DATE_TAG_ARG)

ffmpeg:
	IMAGE_BASE="$(FFMPEG_IMAGE)" scripts/build-ffmpeg.sh --platforms "$(PLATFORMS)" $(DATE_TAG_ARG)

ffmpeg-pytorch:
	IMAGE_BASE="$(IMAGE_BASE)" FFMPEG_IMAGE="$(FFMPEG_IMAGE)" scripts/build-ffmpeg-pytorch.sh $(TAG_ARG) --platforms "$(PLATFORMS)" $(DATE_TAG_ARG)

vllm:
	IMAGE_BASE="$(IMAGE_BASE)" scripts/build-vllm.sh $(TAG_ARG) --platforms "$(PLATFORMS)" $(DATE_TAG_ARG)

# CUDA toolkit images are registry manifest copies, so even this non-prefixed
# target publishes to PUSH_CUDA_TOOLKIT_IMAGE and never creates a local image.
cuda-toolkit:
	IMAGE_BASE="$(PUSH_CUDA_TOOLKIT_IMAGE)" scripts/build-cuda-toolkit.sh $(TAG_ARG) $(DATE_TAG_ARG)

push:
	$(MAKE) push-ffmpeg
	$(MAKE) push-pytorch TAG=all
	$(MAKE) push-ffmpeg-pytorch TAG=all
	$(MAKE) push-vllm TAG=all
	$(MAKE) push-cuda-toolkit TAG=all

push-pytorch:
	IMAGE_BASE="$(PUSH_IMAGE_BASE)" scripts/build-pytorch.sh $(TAG_ARG) --push $(DATE_TAG_ARG)

push-ffmpeg:
	IMAGE_BASE="$(PUSH_FFMPEG_IMAGE)" scripts/build-ffmpeg.sh --platforms "$(FFMPEG_PUSH_PLATFORMS)" --push $(DATE_TAG_ARG)

push-ffmpeg-pytorch:
	IMAGE_BASE="$(PUSH_IMAGE_BASE)" FFMPEG_IMAGE="$(PUSH_FFMPEG_IMAGE)" scripts/build-ffmpeg-pytorch.sh $(TAG_ARG) --push $(DATE_TAG_ARG)

push-vllm:
	IMAGE_BASE="$(PUSH_IMAGE_BASE)" scripts/build-vllm.sh $(TAG_ARG) --push $(DATE_TAG_ARG)

push-cuda-toolkit: cuda-toolkit
