ARCHS = armv7
TARGET = iphone:clang:10.3:6.0
THEOS_PACKAGE_COMPRESS = gzip
_THEOS_PLATFORM_DPKG_DEB_COMPRESSION = gzip

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = Switcher6
Switcher6_FILES = Tweak.xm
Switcher6_CFLAGS = -fobjc-arc -Wno-deprecated-declarations
Switcher6_FRAMEWORKS = UIKit Foundation CoreGraphics QuartzCore Accelerate

include $(THEOS_MAKE_PATH)/tweak.mk
