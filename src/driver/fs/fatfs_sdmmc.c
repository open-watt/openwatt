#include <stdbool.h>
#include <stdint.h>

#include "driver/sdmmc_host.h"
#include "sdmmc_cmd.h"
#include "sd_pwr_ctrl_by_on_chip_ldo.h"

#include "ff.h"
#include "diskio.h"

// WT99P4C5-S1: the SD socket is wired to the slot 0 IOMUX. Slot 1 is for the C5.
static sdmmc_card_t card;
static sd_pwr_ctrl_handle_t power;
static bool slot_open;
static bool ready;
static bool lost_card;

void ow_fatfs_close_sdmmc(void)
{
    if (slot_open)
        sdmmc_host_deinit_slot(SDMMC_HOST_SLOT_0);
    if (power)
        sd_pwr_ctrl_del_on_chip_ldo(power);
    power = NULL;
    slot_open = false;
    ready = false;
    lost_card = false;
}

DSTATUS disk_status(BYTE drive)
{
    return drive == 0 && ready ? 0 : STA_NOINIT | STA_NODISK;
}

// FatFs calls this on the file worker. It can retry an empty socket on later
// access, but a card that fails after initialisation needs a fresh mount.
DSTATUS disk_initialize(BYTE drive)
{
    if (drive != 0 || ready || lost_card)
        return disk_status(drive);

    sdmmc_host_t host = SDMMC_HOST_DEFAULT();
    host.slot = SDMMC_HOST_SLOT_0;
    const sd_pwr_ctrl_ldo_config_t ldo = { .ldo_chan_id = 4 };
    sdmmc_slot_config_t slot = SDMMC_SLOT_CONFIG_DEFAULT();
    slot.width = 4;

    if (sd_pwr_ctrl_new_on_chip_ldo(&ldo, &power) != ESP_OK)
        return disk_status(drive);
    host.pwr_ctrl_handle = power;
    if (sdmmc_host_init() != ESP_OK)
        goto fail;
    if (sdmmc_host_init_slot(host.slot, &slot) != ESP_OK)
        goto fail;
    slot_open = true;
    if (sdmmc_card_init(&host, &card) != ESP_OK || card.csd.sector_size != FF_MIN_SS)
        goto fail;
    ready = true;
    return 0;

fail:
    ow_fatfs_close_sdmmc();
    return disk_status(drive);
}

static DRESULT check_transfer(esp_err_t result)
{
    if (result == ESP_OK)
        return RES_OK;
    ready = false;
    lost_card = true;
    return RES_ERROR;
}

static DRESULT transfer(BYTE drive, void *read_buffer, const void *write_buffer, LBA_t sector, UINT count)
{
    if (disk_status(drive))
        return RES_NOTRDY;
    if (!count || sector >= card.csd.capacity || count > card.csd.capacity - sector ||
        count > SIZE_MAX / FF_MIN_SS)
        return RES_PARERR;

    return check_transfer(write_buffer
        ? sdmmc_write_sectors(&card, write_buffer, sector, count)
        : sdmmc_read_sectors(&card, read_buffer, sector, count));
}

DRESULT disk_read(BYTE drive, BYTE *buffer, LBA_t sector, UINT count)
{
    return transfer(drive, buffer, NULL, sector, count);
}

DRESULT disk_write(BYTE drive, const BYTE *buffer, LBA_t sector, UINT count)
{
    return transfer(drive, NULL, buffer, sector, count);
}

DRESULT disk_ioctl(BYTE drive, BYTE command, void *buffer)
{
    if (disk_status(drive))
        return RES_NOTRDY;
    switch (command)
    {
        case CTRL_SYNC:
            // sdmmc_write_sectors waits for the card to finish programming.
            return check_transfer(sdmmc_get_status(&card));
        case GET_SECTOR_COUNT:
            *(LBA_t *)buffer = card.csd.capacity;
            return RES_OK;
        default:
            return RES_PARERR;
    }
}
