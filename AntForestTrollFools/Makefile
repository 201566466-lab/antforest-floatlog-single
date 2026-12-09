SDK := $(shell xcrun --sdk iphoneos --show-sdk-path)
CLANG := $(shell xcrun --sdk iphoneos --find clang)
LIPO := $(shell xcrun --sdk iphoneos --find lipo)
VERSION := v4.0-probe
TARGET := build/AntForestPort-$(VERSION).dylib
IOS14_TARGET := build/AntForestPort-$(VERSION)-iOS14.dylib
FARM_TARGET := build/AntForestFarmOnly-$(VERSION).dylib
FARM_IOS14_TARGET := build/AntForestFarmOnly-$(VERSION)-iOS14.dylib
FRIEND_TARGET := build/AntForestFriendProbe-$(VERSION).dylib
FRIEND_IOS14_TARGET := build/AntForestFriendProbe-$(VERSION)-iOS14.dylib
SOURCES := PortEntry.m antforest/AntForestManager.m antforest/AFFloatLogView.m antforest/StepSimulator.m antforest/DebugTool/Tool.m antforest/DebugTool/UIView+Toast.m
INCLUDES := -Iantforest -Iantforest/Headers/PSDJsBridge -Iantforest/Headers/PSDJsBridge/Protocol -Iantforest/DebugTool
FRAMEWORKS := -framework Foundation -framework UIKit -framework QuartzCore -framework CoreGraphics -framework WebKit
COMMON := -fobjc-arc -dynamiclib $(SOURCES) $(INCLUDES) $(FRAMEWORKS)
FARM_FLAG := -DAF_FARM_ONLY=1
FRIEND_FLAG := -DAF_FRIEND_ONLY=1

.PHONY: all farm friend clean test

all: $(TARGET) $(IOS14_TARGET)

farm: $(FARM_TARGET) $(FARM_IOS14_TARGET)

friend: $(FRIEND_TARGET) $(FRIEND_IOS14_TARGET)

test:
	sh tests/check_water_gift_recheck.sh
	sh tests/check_reward_patrol_paths.sh
	sh tests/check_ocean_task_paths.sh
	sh tests/check_manor_automation_paths.sh
	sh tests/check_farm_task_paths.sh
	sh tests/check_auto_revive_paths.sh

# ---------- 全能版（iOS 15） ----------
$(TARGET): $(SOURCES)
	@mkdir -p build
	$(CLANG) -target arm64-apple-ios15.0 -isysroot $(SDK) $(COMMON) -o build/AntForestPort-arm64-ios15.dylib
	$(CLANG) -target arm64e-apple-ios15.0 -isysroot $(SDK) $(COMMON) -o build/AntForestPort-arm64e-ios15.dylib
	$(LIPO) -create build/AntForestPort-arm64-ios15.dylib build/AntForestPort-arm64e-ios15.dylib -output $@
	rm -f build/AntForestPort-arm64-ios15.dylib build/AntForestPort-arm64e-ios15.dylib

# ---------- 全能版（iOS 14） ----------
$(IOS14_TARGET): $(SOURCES)
	@mkdir -p build
	$(CLANG) -target arm64-apple-ios14.0 -isysroot $(SDK) $(COMMON) -o build/AntForestPort-arm64-ios14.dylib
	$(CLANG) -target arm64e-apple-ios14.0 -isysroot $(SDK) $(COMMON) -o build/AntForestPort-arm64e-ios14.dylib
	$(LIPO) -create build/AntForestPort-arm64-ios14.dylib build/AntForestPort-arm64e-ios14.dylib -output $@
	rm -f build/AntForestPort-arm64-ios14.dylib build/AntForestPort-arm64e-ios14.dylib

# ---------- 农场专版（iOS 15） ----------
$(FARM_TARGET): $(SOURCES)
	@mkdir -p build
	$(CLANG) -target arm64-apple-ios15.0 -isysroot $(SDK) $(FARM_FLAG) $(COMMON) -o build/AntForestFarmOnly-arm64-ios15.dylib
	$(CLANG) -target arm64e-apple-ios15.0 -isysroot $(SDK) $(FARM_FLAG) $(COMMON) -o build/AntForestFarmOnly-arm64e-ios15.dylib
	$(LIPO) -create build/AntForestFarmOnly-arm64-ios15.dylib build/AntForestFarmOnly-arm64e-ios15.dylib -output $@
	rm -f build/AntForestFarmOnly-arm64-ios15.dylib build/AntForestFarmOnly-arm64e-ios15.dylib

# ---------- 农场专版（iOS 14） ----------
$(FARM_IOS14_TARGET): $(SOURCES)
	@mkdir -p build
	$(CLANG) -target arm64-apple-ios14.0 -isysroot $(SDK) $(FARM_FLAG) $(COMMON) -o build/AntForestFarmOnly-arm64-ios14.dylib
	$(CLANG) -target arm64e-apple-ios14.0 -isysroot $(SDK) $(FARM_FLAG) $(COMMON) -o build/AntForestFarmOnly-arm64e-ios14.dylib
	$(LIPO) -create build/AntForestFarmOnly-arm64-ios14.dylib build/AntForestFarmOnly-arm64e-ios14.dylib -output $@
	rm -f build/AntForestFarmOnly-arm64-ios14.dylib build/AntForestFarmOnly-arm64e-ios14.dylib

# ---------- 加好友探测专版（iOS 15） ----------
$(FRIEND_TARGET): $(SOURCES)
	@mkdir -p build
	$(CLANG) -target arm64-apple-ios15.0 -isysroot $(SDK) $(FRIEND_FLAG) $(COMMON) -o build/AntForestFriendProbe-arm64-ios15.dylib
	$(CLANG) -target arm64e-apple-ios15.0 -isysroot $(SDK) $(FRIEND_FLAG) $(COMMON) -o build/AntForestFriendProbe-arm64e-ios15.dylib
	$(LIPO) -create build/AntForestFriendProbe-arm64-ios15.dylib build/AntForestFriendProbe-arm64e-ios15.dylib -output $@
	rm -f build/AntForestFriendProbe-arm64-ios15.dylib build/AntForestFriendProbe-arm64e-ios15.dylib

# ---------- 加好友探测专版（iOS 14） ----------
$(FRIEND_IOS14_TARGET): $(SOURCES)
	@mkdir -p build
	$(CLANG) -target arm64-apple-ios14.0 -isysroot $(SDK) $(FRIEND_FLAG) $(COMMON) -o build/AntForestFriendProbe-arm64-ios14.dylib
	$(CLANG) -target arm64e-apple-ios14.0 -isysroot $(SDK) $(FRIEND_FLAG) $(COMMON) -o build/AntForestFriendProbe-arm64e-ios14.dylib
	$(LIPO) -create build/AntForestFriendProbe-arm64-ios14.dylib build/AntForestFriendProbe-arm64e-ios14.dylib -output $@
	rm -f build/AntForestFriendProbe-arm64-ios14.dylib build/AntForestFriendProbe-arm64e-ios14.dylib

clean:
	rm -rf build
