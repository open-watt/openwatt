module driver.boards.hap_ax2;

version (HapAx2):
version (wifi_radio):

import manager.plugin;

nothrow @nogc:

struct HapAx2Module
{
    mixin DeclareStaticModule!"board.hap_ax2";
nothrow @nogc:

    // Gives the radio processor its firmware and both radios their factory calibration.
    static void init()
    {
        import driver.boards.routerboot : board_wlan_calibration, wlan_workspace_size;
        import urt.driver.ipq6010.wifi : RadioImages, SplitImage, wifi_hw_set_images;
        import urt.log : log_error;
        import urt.mem.alloc : alloc_array, free;

        static immutable helper_header = cast(immutable(ubyte)[])import("m3_fw.mdt");
        static immutable ubyte[][1] helper = [cast(immutable(ubyte)[])import("m3_fw.b02")];
        static immutable processor_header = cast(immutable(ubyte)[])import("q6_fw.mdt");
        static immutable ubyte[][6] processor = [
            cast(immutable(ubyte)[])import("q6_fw.b02"), cast(immutable(ubyte)[])import("q6_fw.b03"), cast(immutable(ubyte)[])import("q6_fw.b04"),
            cast(immutable(ubyte)[])import("q6_fw.b05"), cast(immutable(ubyte)[])import("q6_fw.b07"), cast(immutable(ubyte)[])import("q6_fw.b08"),
        ];

        auto workspace = alloc_array!ubyte(wlan_workspace_size);
        const unpacked = workspace.ptr ? board_wlan_calibration(workspace) : null;
        auto calibration = alloc_array!ubyte(unpacked.length);
        if (unpacked.length && calibration.ptr)
        {
            calibration[] = unpacked[];
            // The driver keeps all of these for when it restarts the radios.
            wifi_hw_set_images(RadioImages(SplitImage(processor_header, processor[]), SplitImage(helper_header, helper[]), calibration));
        }
        else
            log_error("wifi", "no calibration for the radios");
        free(workspace);
    }
}
