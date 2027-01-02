// The fixture exposes just the factory app. Leave NVS uninitialized.
void __wrap_urt_esp_nvs_init(void) {}

// Faults for the scan probe.
int probe_fail_read = -1, probe_refuse_stop, probe_reads, probe_clears;
int __real_esp_wifi_scan_get_ap_record(void *record);
int __wrap_esp_wifi_scan_get_ap_record(void *record)
{
    if (probe_reads++ == probe_fail_read)
        return -1;
    return __real_esp_wifi_scan_get_ap_record(record);
}
int __real_esp_wifi_scan_stop(void);
int __wrap_esp_wifi_scan_stop(void) { return probe_refuse_stop ? -1 : __real_esp_wifi_scan_stop(); }
int __real_esp_wifi_clear_ap_list(void);
int __wrap_esp_wifi_clear_ap_list(void) { ++probe_clears; return __real_esp_wifi_clear_ap_list(); }
