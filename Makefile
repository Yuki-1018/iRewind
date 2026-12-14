export THEOS ?= $(HOME)/theos
# iOS 26 SDK: standard bars/controls adopt Liquid Glass on iOS 26+;
# deployment target stays 15.0. The SDK must exist at
# $THEOS/sdks/iPhoneOS26.5.sdk (copy it from Xcode 26.x, or a community
# SDK mirror such as xybp888/iOS-SDKs).
export TARGET := iphone:clang:26.5:15.0
# The Linux toolchain's clang predates the iOS 26 SDK modulemaps;
# textual header inclusion works fine without modules.
export ARCHS := arm64
export PACKAGE_VERSION := 1.0.0

include $(THEOS)/makefiles/common.mk

APPLICATION_NAME := iRewind

iRewind_FILES := \
	$(wildcard iRewind/*.m) \
	$(wildcard iRewind/Store/*.m) \
	$(wildcard iRewind/Decrypt/*.m) \
	$(wildcard iRewind/Install/*.m) \
	$(wildcard iRewind/UI/*.m) \
	$(wildcard iRewind/Helper/*.m) \
	$(shell find ThirdParty/MBProgressHUD -name '*.m' | sort) \
	ThirdParty/FairPlayed/fpcore.c

iRewind_FRAMEWORKS := Foundation UIKit CoreGraphics QuartzCore CoreImage Security UniformTypeIdentifiers MobileCoreServices
iRewind_LIBRARIES := archive z
iRewind_CFLAGS := -fobjc-arc -I. -IiRewind -IiRewind/Store -IiRewind/Decrypt -IiRewind/Install -IiRewind/UI -IiRewind/Helper -IThirdParty -IThirdParty/MBProgressHUD -IThirdParty/FairPlayed -Wno-deprecated-declarations -Wno-unused-parameter -Wno-comment -Wno-unused-property-ivar -Wno-nullability-completeness -Wno-shadow
# UIKit headers import UIUtilities, which lives in SubFrameworks in
# the iOS 26 SDK.
iRewind_CFLAGS += -F$(SYSROOT)/System/Library/SubFrameworks
iRewind_RESOURCE_DIRS := Resources

# Embedded ipatool engine (Go c-archive + Unicorn). Build it first with
# `make go-bridge`; when the archives are absent the app still builds and the
# Objective-C MZFinance client is used as a fallback (see IRGoBridge).
GO_BRIDGE_ARCHIVE := GoBridge/libPancakeIPATool.a
GO_UNICORN_ARCHIVE := GoBridge/libunicorn.a
ifeq ($(wildcard $(GO_BRIDGE_ARCHIVE)),)
$(warning GoBridge archives not found: building WITHOUT the embedded ipatool engine (MZFinance fallback only, login will not work against the current Store spec). Run `make go-bridge` first.)
else ifeq ($(wildcard $(GO_UNICORN_ARCHIVE)),)
$(error GoBridge/libPancakeIPATool.a exists but libunicorn.a is missing; re-run `make go-bridge`)
else
iRewind_LDFLAGS := -L$(CURDIR)/GoBridge -Wl,-force_load,$(CURDIR)/GoBridge/libunicorn.a -Wl,-export_dynamic -lPancakeIPATool
iRewind_FRAMEWORKS += SystemConfiguration
endif

# (see TARGET note: no clang modules with the old Linux toolchain)
MODULESFLAGS :=

include $(THEOS)/makefiles/application.mk

after-all::
	@echo "built: $(THEOS_STAGING_DIR)/Applications/$(APPLICATION_NAME).app"

# Decode app icons (stored as base64 text in the repository):
#   make icons
icons:
	sh ./scripts/decode-icons.sh

ifeq ($(wildcard Resources/Icon-1024.png),)
ifeq ($(filter icons fairplay go-bridge,$(MAKECMDGOALS)),)
$(error Resources/Icon-*.png missing; run `make icons` first)
endif
endif

# Fetch the FairPlayed decryption core (not vendored; see script header):
#   make fairplay
fairplay:
	sh ./scripts/fetch-fairplayed.sh

ifeq ($(wildcard ThirdParty/FairPlayed/fpcore.c),)
ifeq ($(filter icons fairplay go-bridge,$(MAKECMDGOALS)),)
$(error ThirdParty/FairPlayed/fpcore.c missing; run `make fairplay` first)
endif
endif

# Build the embedded ipatool engine (Unicorn TCI + Go c-archive for iOS arm64):
#   make go-bridge && make
go-bridge:
	sh ./scripts/build-go-bridge.sh

# Package the built .app as an IPA into dist/ (root _CodeSignature and
# embedded.mobileprovision removed; sign it with your own tool):
#   make ipa
ipa: all
	sh ./scripts/make-unsigned-ipa.sh

.PHONY: go-bridge ipa fairplay icons
