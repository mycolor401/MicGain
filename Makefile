THEOS ?= /var/mobile/theos

TARGET = iphone:clang:latest:15.0
ARCHS = arm64 arm64e

INSTALL_TARGET_PROCESSES = SpringBoard

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = MicGain

MicGain_FILES = Tweak.x
MicGain_CFLAGS = -fobjc-arc -Wno-undeclared-selector -Wno-deprecated-declarations
MicGain_FRAMEWORKS = Foundation

SUBPROJECTS = prefs tool daemon probe

include $(THEOS_MAKE_PATH)/tweak.mk
include $(THEOS_MAKE_PATH)/aggregate.mk
