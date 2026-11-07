# NRadio C2000-MAX · ImmortalWrt 25.12
#
#   make                  build firmware + SD image (default)
#   make firmware         build firmware only
#   make image            re-pack the SD image from an existing build
#   make with-pwmfan      build with the optional 4-pin PWM fan enabled
#   make PWM_FAN=1        same as `make with-pwmfan`
#   make no-qmodem        build the legacy 5g-up dialer instead of QModem
#   make flash DEV=/dev/sdX
#   make clean
#
JOBS ?= $(shell nproc 2>/dev/null || echo 4)

# The board has the PWM fan header but ships without a fan, so the driver
# and the DTS fan/pwm nodes stay disabled unless explicitly requested.
ifeq ($(PWM_FAN),1)
BUILD_ARGS += --with-pwmfan
endif

ifeq ($(QMODEM),0)
BUILD_ARGS += --no-qmodem
endif

.PHONY: all build firmware image with-pwmfan no-qmodem flash clean help

all: build

build:
	JOBS=$(JOBS) ./scripts/build.sh $(BUILD_ARGS)

firmware:
	JOBS=$(JOBS) ./scripts/build.sh --firmware-only $(BUILD_ARGS)

image:
	./scripts/make-sd-image.sh

with-pwmfan:
	JOBS=$(JOBS) ./scripts/build.sh --with-pwmfan

no-qmodem:
	JOBS=$(JOBS) ./scripts/build.sh --no-qmodem

flash:
	@test -n "$(DEV)" || { echo "usage: make flash DEV=/dev/sdX"; exit 1; }
	sudo ./scripts/flash-sd.sh "$(DEV)"

clean:
	rm -rf out build

help:
	@sed -n '3,10p' Makefile | sed 's/^# \{0,1\}//'
