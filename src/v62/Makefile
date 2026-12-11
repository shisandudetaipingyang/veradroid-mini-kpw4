# VeraDroid-Mini-KPW4 v6.2 Build & Verification Makefile
# Targets:
#   make test-host   : build & run host unit tests (x86_64)
#   make arm-check   : cross-compile ARMv7-A Cortex-A9 + NEON objects & verify IDIV_COUNT=0
#   make kernel-ko   : build Linux 4.1.15-lab126 kernel module (set KDIR=/root/kwork/out-vnd)

CC       ?= gcc
ARM_CC   ?= arm-linux-gnueabihf-gcc
ARM_OBJ  ?= arm-linux-gnueabihf-objdump
OUT      ?= ../../out/v62

CFLAGS_COMMON := -O2 -Wall -Wextra -Iinclude
CFLAGS_ARM    := -O2 -Wall -Wextra -Iinclude -mcpu=cortex-a9 -mfpu=neon -mfloat-abi=hard

C_SRCS   := bridge/blue_noise_lut.c bridge/sched_prio.c bridge/epdc_bridge.c cache/cache_mem_guard.c
NEON_SRCS:= neon/vda_neon_row_diff.S neon/vda_neon_blue_noise.S

.PHONY: all test-host arm-check kernel-ko clean

all: test-host arm-check

test-host:
	@mkdir -p $(OUT)
	$(CC) $(CFLAGS_COMMON) -std=gnu11 $(C_SRCS) tests/test_v62_core.c -o $(OUT)/test_v62_host -lpthread
	$(OUT)/test_v62_host

arm-check:
	@mkdir -p $(OUT)/arm
	$(ARM_CC) $(CFLAGS_ARM) -std=gnu11 -c bridge/blue_noise_lut.c -o $(OUT)/arm/blue_noise_lut.o
	$(ARM_CC) $(CFLAGS_ARM) -std=gnu11 -c bridge/sched_prio.c -o $(OUT)/arm/sched_prio.o
	$(ARM_CC) $(CFLAGS_ARM) -std=gnu11 -c bridge/epdc_bridge.c -o $(OUT)/arm/epdc_bridge.o
	$(ARM_CC) $(CFLAGS_ARM) -std=gnu11 -c cache/cache_mem_guard.c -o $(OUT)/arm/cache_mem_guard.o
	$(ARM_CC) $(CFLAGS_ARM) -c neon/vda_neon_row_diff.S -o $(OUT)/arm/vda_neon_row_diff.o
	$(ARM_CC) $(CFLAGS_ARM) -c neon/vda_neon_blue_noise.S -o $(OUT)/arm/vda_neon_blue_noise.o
	$(ARM_CC) $(CFLAGS_ARM) -std=gnu11 -static $(OUT)/arm/*.o tests/test_v62_core.c -o $(OUT)/arm/test_v62_arm -lpthread
	@IDIV=$$($(ARM_OBJ) -d $(OUT)/arm/blue_noise_lut.o $(OUT)/arm/sched_prio.o $(OUT)/arm/epdc_bridge.o $(OUT)/arm/cache_mem_guard.o $(OUT)/arm/vda_neon_row_diff.o $(OUT)/arm/vda_neon_blue_noise.o | grep -cE '\b[su]div\b' || true); \
	echo "ARMV7_IDIV_COUNT=$$IDIV"; \
	test "$$IDIV" -eq 0
	@ls -lh $(OUT)/arm/test_v62_arm

kernel-ko:
	@test -n "$(KDIR)" || (echo "Set KDIR=/path/to/imx-4.1.15-build"; exit 1)
	$(MAKE) -C $(KDIR) M=$(CURDIR)/kernel ARCH=arm CROSS_COMPILE=$(CROSS_COMPILE) modules

clean:
	rm -rf $(OUT)
