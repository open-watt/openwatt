# FS_BACKEND=yaffs selects this. YAFFS is GPL v2, so an image that links it must not be distributed.
YAFFS_REV := 42b5d095bbbac2961902e51dbe24db373fff16af
YAFFS_URL := https://github.com/kempniu/yaffs2.git
YAFFS_CFLAGS := $(BAREMETAL_CFLAGS) $(BAREMETAL_SPECS) -Dprintf=ow_yaffs_printf -Dputs=ow_yaffs_puts
YAFFS_AR := $(BAREMETAL_GCC:-gcc=-ar)
YAFFS_LIBC := $(or $(BAREMETAL_LIBC),$(shell $(BAREMETAL_GCC) $(BAREMETAL_CFLAGS) --print-file-name=libc.a))

ifneq ($(filter $(BOARD),rb760igs hap-ac2 hap-ax2),)
    # Use contents so a fresh checkout can reuse an archive restored by CI.
    YAFFS_KEY := $(shell inputs=$$({ \
        printf '%s\n' '$(YAFFS_URL)' '$(YAFFS_REV)' '$(YAFFS_CFLAGS)' '$(YAFFS_AR)' && \
        "$(BAREMETAL_GCC)" -dumpmachine && "$(BAREMETAL_GCC)" -dumpfullversion && \
        sha256sum platforms/routerboot-common/yaffs.mk platforms/routerboot-common/build-yaffs.sh platforms/routerboot-common/yaffs.c \
            "$(YAFFS_LIBC)"; \
    }) && printf '%s\n' "$$inputs" | sha256sum | cut -d' ' -f1)
    ifeq ($(YAFFS_KEY),)
        $(error Could not fingerprint the YAFFS build inputs. Check the board compiler and libc)
    endif

    YAFFS_ARCHIVE := obj/deps/$(BOARD)/yaffs/$(YAFFS_KEY)/libyaffs.a


$(YAFFS_ARCHIVE):
	@echo "Fetching YAFFS $(YAFFS_REV) and building libyaffs.a"
	@set -eu; mkdir -p "$(@D)"; temp=$$(mktemp -d "$(@D)/.build.XXXXXX"); \
	trap 'rm -rf -- "$$temp"' EXIT; \
	git init --quiet "$$temp/src"; \
	git -C "$$temp/src" fetch --quiet --depth=1 "$(YAFFS_URL)" "$(YAFFS_REV)"; \
	git -C "$$temp/src" checkout --quiet --detach FETCH_HEAD; \
	(cd "$$temp/src/direct" && sh handle_common.sh copy) > "$$temp/prepare.log" 2>&1 || \
	    { cat "$$temp/prepare.log"; exit 1; }; \
	CC="$(BAREMETAL_GCC)" AR="$(YAFFS_AR)" bash platforms/routerboot-common/build-yaffs.sh "$$temp/src" "$$temp" $(YAFFS_CFLAGS); \
	mv -f -- "$$temp/libyaffs.a" "$@"
else
    $(error fs_yaffs requires BOARD=rb760igs, hap-ac2 or hap-ax2)
endif

PLATFORM_DEPS += $(YAFFS_ARCHIVE)
