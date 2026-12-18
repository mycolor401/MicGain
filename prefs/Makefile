TARGET = iphone:clang:latest:15.0
ARCHS = arm64 arm64e

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = MicGainPrefs

MicGainPrefs_FILES = MicGainRootListController.m
MicGainPrefs_INSTALL_PATH = /Library/PreferenceBundles
MicGainPrefs_FRAMEWORKS = UIKit
MicGainPrefs_PRIVATE_FRAMEWORKS = Preferences
MicGainPrefs_CFLAGS = -fobjc-arc

include $(THEOS_MAKE_PATH)/bundle.mk

internal-stage::
	$(ECHO_NOTHING)mkdir -p "$(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences"$(ECHO_END)
	$(ECHO_NOTHING)cp entry.plist "$(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences/MicGainPrefs.plist"$(ECHO_END)
