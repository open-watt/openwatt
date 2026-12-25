#include "esp_lcd_panel_ops.h"
#include "esp_lcd_panel_rgb.h"
#include "esp_timer.h"
#include <stdatomic.h>

static atomic_uint frames;
static atomic_uint armed;
static atomic_uint vsync_us;
static unsigned frame_us, frame_lines, back_porch;
extern bool ow_4848_vblank_from_isr(void);

static bool on_vsync(esp_lcd_panel_handle_t panel, const esp_lcd_rgb_panel_event_data_t *event, void *context)
{
    atomic_store_explicit(&vsync_us, (unsigned)esp_timer_get_time(), memory_order_relaxed);
    atomic_store_explicit(&frames, atomic_load_explicit(&frames, memory_order_relaxed) + 1, memory_order_relaxed);
    return atomic_load_explicit(&armed, memory_order_acquire) &&
           atomic_exchange_explicit(&armed, 0, memory_order_acq_rel) && ow_4848_vblank_from_isr();
}

void ow_4848_arm_vblank(void)
{
    atomic_store_explicit(&armed, 1, memory_order_release);
}

unsigned ow_4848_frame_count(void)
{
    return atomic_load_explicit(&frames, memory_order_relaxed);
}

// Time until the next read deadline for this row. VSYNC_END precedes the back porch.
unsigned ow_4848_scan_delay_us(unsigned row, unsigned lead_us)
{
    unsigned edge = atomic_load_explicit(&vsync_us, memory_order_relaxed);
    unsigned elapsed = (unsigned)esp_timer_get_time() - edge;
    unsigned row_us = (back_porch + row) * frame_us / frame_lines;
    return (frame_us + row_us - lead_us + frame_us - elapsed % frame_us) % frame_us;
}

esp_err_t ow_4848_rgb_open(esp_lcd_panel_handle_t *panel, void **pixels)
{
    const esp_lcd_rgb_panel_config_t config = {
        .clk_src = LCD_CLK_SRC_DEFAULT,
        .timings = {
            .pclk_hz = 16000000,
            .h_res = 480, .v_res = 480,
            .hsync_pulse_width = 10, .hsync_back_porch = 10, .hsync_front_porch = 20,
            .vsync_pulse_width = 10, .vsync_back_porch = 10, .vsync_front_porch = 10,
        },
        .data_width = 16,
        .in_color_format = LCD_COLOR_FMT_RGB565,
        .num_fbs = 1,
        .dma_burst_size = 64,
        .hsync_gpio_num = 16, .vsync_gpio_num = 17, .de_gpio_num = 18, .pclk_gpio_num = 21,
        .disp_gpio_num = -1,
        .data_gpio_nums = {4, 5, 6, 7, 15, 8, 20, 3, 46, 9, 10, 11, 12, 13, 14, 0},
        .flags.fb_in_psram = 1,
    };
    const esp_lcd_rgb_timing_t *t = &config.timings;
    unsigned line_clocks = t->h_res + t->hsync_pulse_width + t->hsync_back_porch + t->hsync_front_porch;
    back_porch = t->vsync_back_porch;
    frame_lines = t->v_res + t->vsync_pulse_width + back_porch + t->vsync_front_porch;
    frame_us = (uint64_t)line_clocks * frame_lines * 1000000 / t->pclk_hz;
    esp_err_t err = esp_lcd_new_rgb_panel(&config, panel);
    if (err != ESP_OK)
        return err;
    const esp_lcd_rgb_panel_event_callbacks_t events = { .on_vsync = on_vsync };
    atomic_store_explicit(&armed, 0, memory_order_relaxed);
    err = esp_lcd_rgb_panel_register_event_callbacks(*panel, &events, NULL);
    if (err == ESP_OK)
        err = esp_lcd_rgb_panel_get_frame_buffer(*panel, 1, pixels);
    if (err == ESP_OK)
        err = esp_lcd_panel_init(*panel);
    if (err != ESP_OK) {
        esp_lcd_panel_del(*panel);
        *panel = NULL;
        *pixels = NULL;
    }
    return err;
}
