TARGET = iphone:clang:latest:15.0
ARCHS = arm64 arm64e

include $(THEOS)/makefiles/common.mk

TOOL_NAME = micgainctl

micgainctl_FILES = main.m
micgainctl_FRAMEWORKS = Foundation AudioToolbox
micgainctl_CFLAGS = -fobjc-arc -Wno-deprecated-declarations
micgainctl_ENTITLEMENTS = entitlements.plist

include $(THEOS_MAKE_PATH)/tool.mk
