# NRadio C2000-MAX · ImmortalWrt 25.12
#
#   make            build firmware + SD image (default)
#   make firmware   build firmware only
#   make image      re-pack the SD image from an existing build
#   make flash DEV=/dev/sdX
#   make clean
#
JOBS ?= $(shell nproc 2>/dev/null || echo 4)

.PHONY: all build firmware image flash clean help

all: build

build:
	JOBS=$(JOBS) ./scripts/build.sh

firmware:
	JOBS=$(JOBS) ./scripts/build.sh --firmware-only

image:
	./scripts/make-sd-image.sh

flash:
	@test -n "$(DEV)" || { echo "usage: make flash DEV=/dev/sdX"; exit 1; }
	sudo ./scripts/flash-sd.sh "$(DEV)"

clean:
	rm -rf out build

help:
	@sed -n '2,10p' Makefile | sed 's/^# \{0,1\}//'
