# Ebyte NB183, CH32V307 with a 192 KiB code mirror and 128 KiB SRAM.
BOARD_PLATFORM := ch32v307
BOARD_FLASH_SIZE := 480KB
BOARD_PSRAM_SIZE := 0MB
FEATURES ?= switch
USE_ETHERNET := 1
BOARD_MODULES := modbus_iface inet dhcp_client
BOARD_WITHOUT := ecdsa i2c sync profile vlan rdp pcap_binary pcap_cli wpan spi sfp
DFLAGS += -d-version=EbyteNB183 -flto=full -L-mllvm -L-target-abi=ilp32f
