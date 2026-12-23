TARGET = iphone:clang:latest:15.0
ARCHS = arm64 arm64e

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = KGProbe

KGProbe_FILES = Tweak.x
KGProbe_CFLAGS = -fobjc-arc -Wno-deprecated-declarations
KGProbe_FRAMEWORKS = Foundation AVFoundation

include $(THEOS_MAKE_PATH)/tweak.mk
