module driver.boards.hap_ac2;

version (HapAc2):
version (wifi_radio):

import manager.plugin;

nothrow @nogc:

struct HapAc2Module
{
    mixin DeclareStaticModule!"board.hap_ac2";
nothrow @nogc:

    // Gives each radio its firmware and its own factory calibration.
    static void init()
    {
        import driver.boards.rand_test : bench_start;
        bench_start();
        import driver.boards.routerboot : board_wlan_calibration, wlan_block_size, wlan_record_size;
        import urt.driver.ipq4018.firmware : board_data_length;
        import urt.driver.ipq4018.radio : num_radios, RadioImages;
        import urt.driver.ipq4018.wifi : wifi_hw_set_images;
        import urt.log : log_error;
        import urt.mem.alloc : alloc_array, free;

        static immutable firmware = cast(immutable(ubyte)[])import("firmware-5.bin");
        static immutable dictionary = cast(immutable(ubyte)[])import("lzor-dictionary.bin");
        static assert(dictionary.length == 1380 && wlan_block_size == board_data_length);
        auto workspace = alloc_array!ubyte(0x4000);
        if (!workspace.ptr)
        {
            log_error("wifi", "no memory for calibration");
            return;
        }
        scope (exit) free(workspace);
        foreach (ubyte port; 0 .. num_radios)
        {
            auto record = alloc_array!ubyte(wlan_record_size);
            if (!record.ptr)
            {
                log_error("wifi", "no memory for radio ", port);
                continue;
            }
            if (!board_wlan_calibration(port, dictionary, workspace, record[0 .. wlan_record_size]))
            {
                free(record);
                log_error("wifi", "invalid calibration for radio ", port);
                continue;
            }
            // The driver keeps both slices for subsequent radio restarts.
            wifi_hw_set_images(port, RadioImages(firmware, record[0 .. wlan_block_size], record[wlan_block_size .. $]));
        }
    }
}
