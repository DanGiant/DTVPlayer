# DTVPlayer — DCDTV330 macOS Objective-C client
APP_NAME     := DTVPlayer
BUILD        := build
APP          := $(BUILD)/$(APP_NAME).app
MACOS_DIR    := $(APP)/Contents/MacOS
RES_DIR      := $(APP)/Contents/Resources
FW_DIR       := $(APP)/Contents/Frameworks

DCDTV_ROOT   ?= ../dcdtv330-mac
DCDTV_INC    := $(DCDTV_ROOT)/include
DCDTV_LIBDIR := $(DCDTV_ROOT)/build
DCDTV_LIB    := $(DCDTV_LIBDIR)/libdcdtv330.a

# Prefer locally built FFmpeg (AVS1-P16 / AVS+) over Homebrew JiZhun-only cavs.
FFMPEG_PREFIX ?= vendor/ffmpeg-prefix
ifeq ($(wildcard $(FFMPEG_PREFIX)/lib/libavcodec.dylib),)
  FFMPEG_CFLAGS := $(shell pkg-config --cflags libavformat libavcodec libavutil libswscale libswresample)
  FFMPEG_LIBS   := $(shell pkg-config --libs libavformat libavcodec libavutil libswscale libswresample)
  FFMPEG_BUNDLE := 0
else
  FFMPEG_CFLAGS := -I$(FFMPEG_PREFIX)/include
  FFMPEG_LIBS   := -L$(FFMPEG_PREFIX)/lib -lavformat -lavcodec -lswscale -lswresample -lavutil
  FFMPEG_LIBS   += -Wl,-rpath,@executable_path/../Frameworks
  FFMPEG_BUNDLE := 1
endif

CC       := clang
MIN_MACOS ?= 11.0
# 1=允许 CORRUPT 视频包装入解码器（默认）；0=丢弃后再解。例：make DTV_ALLOW_CORRUPT_VIDEO=0
DTV_ALLOW_CORRUPT_VIDEO ?= 1
CFLAGS   := -fobjc-arc -Wall -Wextra -Wno-unused-parameter -O2 -g
CFLAGS   += -mmacosx-version-min=$(MIN_MACOS)
CFLAGS   += -ISources -I$(DCDTV_INC) $(FFMPEG_CFLAGS)
CFLAGS   += -DDTV_ALLOW_CORRUPT_VIDEO=$(DTV_ALLOW_CORRUPT_VIDEO)
LDFLAGS  := -mmacosx-version-min=$(MIN_MACOS)
LDFLAGS  += -L$(DCDTV_LIBDIR) -ldcdtv330 $(FFMPEG_LIBS)
LDFLAGS  += -framework Cocoa -framework IOKit -framework CoreFoundation -framework AudioToolbox
LDFLAGS  += -framework CoreVideo -framework CoreMedia

SRCS := \
	Sources/main.m \
	Sources/AppDelegate.m \
	Sources/MainViewController.m \
	Sources/DeviceManager.m \
	Sources/Channel.m \
	Sources/FrequencyMux.m \
	Sources/ChannelStore.m \
	Sources/ChannelScanner.m \
	Sources/TSPATParser.m \
	Sources/VideoView.m \
	Sources/MediaQueues.m \
	Sources/TSPlayer.m

OBJS := $(SRCS:Sources/%.m=$(BUILD)/obj/%.o)

DIST_DIR   := dist
DIST_ZIP   := $(DIST_DIR)/DTVPlayer-macOS.zip

.PHONY: all clean run lib ensure-lib dist

all: ensure-lib $(APP)

ensure-lib:
	@if [ ! -f "$(DCDTV_LIB)" ]; then \
		echo "Building libdcdtv330…"; \
		$(MAKE) -C $(DCDTV_ROOT); \
	fi

$(BUILD)/obj:
	mkdir -p $(BUILD)/obj

$(BUILD)/obj/%.o: Sources/%.m | $(BUILD)/obj
	$(CC) $(CFLAGS) -c $< -o $@

$(BUILD)/$(APP_NAME): $(OBJS) $(DCDTV_LIB)
	$(CC) $(OBJS) $(LDFLAGS) -o $@

$(APP): $(BUILD)/$(APP_NAME) Info.plist Resources/Frequencies.json Resources/dvb-usb-dcdtv330-01.fw Resources/AppIcon.icns Resources/radio-placeholder.png
	mkdir -p $(MACOS_DIR) $(RES_DIR)
	cp $(BUILD)/$(APP_NAME) $(MACOS_DIR)/
	cp Info.plist $(APP)/Contents/
	cp Resources/Frequencies.json $(RES_DIR)/
	cp Resources/dvb-usb-dcdtv330-01.fw $(RES_DIR)/
	cp Resources/AppIcon.icns $(RES_DIR)/
	cp Resources/radio-placeholder.png $(RES_DIR)/
	@if [ "$(FFMPEG_BUNDLE)" = "1" ]; then \
		mkdir -p $(FW_DIR); \
		for lib in libavutil libavcodec libavformat libswscale libswresample; do \
			src=$$(readlink -f "$(FFMPEG_PREFIX)/lib/$${lib}.dylib" 2>/dev/null || true); \
			[ -n "$$src" ] || src=$$(ls $(FFMPEG_PREFIX)/lib/$${lib}.*.dylib 2>/dev/null | grep -E 'lib[a-z]+\.[0-9]+\.[0-9]+\.[0-9]+\.dylib$$' | head -1); \
			[ -n "$$src" ] || src="$(FFMPEG_PREFIX)/lib/$${lib}.dylib"; \
			base=$$(basename "$$src"); \
			cp -f "$$src" "$(FW_DIR)/$$base"; \
			ln -sf "$$base" "$(FW_DIR)/$${lib}.dylib"; \
			maj=$$(echo "$$base" | sed -E 's/^('"$${lib}"'\.[0-9]+)\..*/\1.dylib/'); \
			[ -n "$$maj" ] && [ "$$maj" != "$$base" ] && ln -sf "$$base" "$(FW_DIR)/$$maj"; \
			install_name_tool -id "@rpath/$$base" "$(FW_DIR)/$$base" 2>/dev/null || true; \
		done; \
		for dylib in $(FW_DIR)/*.dylib; do \
			[ -f "$$dylib" ] || continue; \
			[ -L "$$dylib" ] && continue; \
			otool -L "$$dylib" | awk '/ffmpeg-prefix\/lib\// {print $$1}' | while read dep; do \
				depbase=$$(basename "$$dep"); \
				install_name_tool -change "$$dep" "@rpath/$$depbase" "$$dylib" 2>/dev/null || true; \
			done; \
		done; \
		otool -L $(MACOS_DIR)/$(APP_NAME) | awk '/ffmpeg-prefix\/lib\// {print $$1}' | while read dep; do \
			depbase=$$(basename "$$dep"); \
			install_name_tool -change "$$dep" "@rpath/$$depbase" $(MACOS_DIR)/$(APP_NAME) 2>/dev/null || true; \
		done; \
		echo "Bundled vendor FFmpeg dylibs into Frameworks"; \
	fi
	@echo "Built $(APP)"

run: $(APP)
	open $(APP)

# Self-contained zip for other Macs (macOS 11+). No Homebrew required.
dist: $(APP)
	@mkdir -p $(DIST_DIR)
	@rm -f $(DIST_ZIP)
	@# Fail packaging if any Homebrew absolute deps remain
	@bad=$$(find $(FW_DIR) -name '*.dylib' ! -type l -print0 | xargs -0 otool -L 2>/dev/null | \
		awk '/\/usr\/local\/|\/opt\/homebrew\// {print}' || true); \
	if [ -n "$$bad" ]; then \
		echo "ERROR: app still links Homebrew libs:"; echo "$$bad"; exit 1; \
	fi
	@ditto -c -k --keepParent $(APP) $(DIST_ZIP)
	@echo "Packaged $(DIST_ZIP)"
	@ls -lh $(DIST_ZIP)
	@echo "Distribute that zip; recipient unzips and runs DTVPlayer.app (macOS 11+)."

clean:
	rm -rf $(BUILD) $(DIST_DIR)

# Convenience: copy local dcdtv header for IDE browsing
sync-header:
	cp $(DCDTV_INC)/dcdtv330.h Sources/dcdtv330.h
