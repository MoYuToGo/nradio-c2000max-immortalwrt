# NRadio C2000-MAX · ImmortalWrt 25.12
#
#HELP-BEGIN
#   make                                  firmware + SD image + sysupgrade tar (qmodem + mt76)
#   make firmware                         compile kernel/rootfs only (no SD image)
#   make image                            re-pack the SD image + tar of the last build
#   make sysupgrade                       build only the SD sysupgrade tar from out/
#   make prepare                          resolve + verify the variant, stop before compiling
#   make variants                         list the variants available on each axis
#   make flash DEV=/dev/sdX               flash the newest image (IMG=path to override)
#   make reset-src                        restore the source tree (drop applied patches)
#   make clean                            delete out/ and build/
#   make help                             show this text
#
# The variant is a variable, not a target (axes are described in scripts/build.sh):
#   MODEM_MANAGER=  cellular stack   qmodem (default) | mt5700 | 5gmodem | simple
#   WIFI=           Wi-Fi driver     mt76 (default)   | (a vendor stack can be added)
#   PWM_FAN=0|1     optional 4-pin PWM fan
#   ALL_KMODS=0|1   build every kernel module package, not just the ones in the
#                   image (default 0).  When enabled, a signed APK feed is packed
#                   into out/nradio_c2000-max-kmods_25.12-<label>-<kver>.tar.gz.
#   SIGN_KEY=path   APK signing key (EC PEM private key); the public half is
#                   derived and embedded in the image.  Without it the source
#                   tree's existing key is used (or OpenWrt generates one).
#   KERNEL_PARTITION_SIZE=<spec>
#                   kernel partition size for the SD image: 32M (default),
#                   dynamic, or dynamic+8M.  dynamic sizes it to the built
#                   kernel FIT (plus the optional margin) to minimize the image;
#                   that leaves less room for later kernels, so sysupgrade may
#                   fail if a future kernel no longer fits the on-card partition.
#
#   make MODEM_MANAGER=mt5700             # luci-app-mt5700 instead of QModem
#   make KERNEL_PARTITION_SIZE=dynamic                # minimum-size kernel partition
#   make KERNEL_PARTITION_SIZE=dynamic+8M             # ... with 8 MiB for later sysupgrade
#   make MODEM_MANAGER=simple PWM_FAN=1   # legacy 5g-up + the optional fan
#   make ALL_KMODS=1                      # full kmods + signed kmods feed
#   make ALL_KMODS=1 SIGN_KEY=key.pem     # ... signed with a specific key
#HELP-END
#
JOBS ?= $(shell nproc 2>/dev/null || echo 4)
MODEM_MANAGER ?= qmodem
WIFI ?= mt76
PWM_FAN ?= 0
# 1 = also produce out/*-sysupgrade.tar (see scripts/make-sysupgrade.sh)
SYSUPGRADE ?= 1
# 1 = build every kmod package and pack a signed kmods feed (default off)
ALL_KMODS ?= 0
# Optional APK signing key (EC PEM).  The public key is derived by build.sh.
SIGN_KEY ?=
# SD kernel partition size: 32M (default), dynamic, or dynamic+<size>.
KERNEL_PARTITION_SIZE ?=

# MODEM is only the internal axis name (build.sh --modem). Accepting it on the
# command line used to be ambiguous with MODEM_MANAGER and could silently build
# the wrong stack, so reject it instead of guessing.
ifneq ($(filter command line environment,$(origin MODEM)),)
  $(error MODEM= is not a make variable any more; pass MODEM_MANAGER=<id>)
endif

BUILD_ARGS := --modem=$(MODEM_MANAGER) --wifi=$(WIFI) $(if $(filter 1,$(PWM_FAN)),--with-pwmfan) \
	$(if $(filter 1,$(ALL_KMODS)),--all-kmods) \
	$(if $(SIGN_KEY),--sign-key="$(SIGN_KEY)") \
	$(if $(KERNEL_PARTITION_SIZE),--kernel-partition-size="$(KERNEL_PARTITION_SIZE)")

# `make image` must not invent a variant: make-sd-image.sh reads out/build-info.txt
# (written by the last build) and refuses to label an image with another variant.
# Only pass an axis that was given explicitly; an unset axis means "don't check".
IMAGE_ENV := $(if $(filter command line environment,$(origin MODEM_MANAGER)),MODEM_MANAGER=$(MODEM_MANAGER))
IMAGE_ENV += $(if $(filter command line environment,$(origin WIFI)),WIFI=$(WIFI))

.PHONY: all build firmware prepare image sysupgrade variants flash reset-src clean help

all: build

build:
	JOBS=$(JOBS) SYSUPGRADE=$(SYSUPGRADE) ./scripts/build.sh $(BUILD_ARGS)

firmware:
	JOBS=$(JOBS) ./scripts/build.sh --firmware-only $(BUILD_ARGS)

prepare:
	JOBS=$(JOBS) ./scripts/build.sh --prepare-only $(BUILD_ARGS)

variants:
	./scripts/build.sh --list-variants

image:
	$(IMAGE_ENV) $(if $(KERNEL_PARTITION_SIZE),KERNEL_PARTITION_SIZE="$(KERNEL_PARTITION_SIZE)") \
		SYSUPGRADE=$(SYSUPGRADE) ./scripts/make-sd-image.sh

# Re-pack only the tar from the last build's out/sd-kernel.itb + rootfs.squashfs
sysupgrade:
	$(IMAGE_ENV) ./scripts/make-sysupgrade.sh

reset-src:
	./scripts/reset-src.sh

flash:
	@test -n "$(DEV)" || { echo "usage: make flash DEV=/dev/sdX [IMG=path]"; exit 1; }
	sudo ./scripts/flash-sd.sh "$(DEV)" $(IMG)

clean:
	rm -rf out build

help:
	@sed -n '/^#HELP-BEGIN$$/,/^#HELP-END$$/p' Makefile | sed '1d;$$d;s/^# \{0,1\}//'
