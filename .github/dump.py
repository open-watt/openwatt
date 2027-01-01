p='src/protocol/zigbee/package.d'
s=open(p).read()
a='    assert(visible[].contains(prefix));\n'
assert s.count(a)==1
s=s.replace(a,a+'''    {
        import urt.io : writeln;
        node.initialised = 0xFF;
        node.name = StringLit!"porch";
        node.lqi = 152;
        node.rssi = -62;
        node.last_seen = getSysTime();
        node.desc.type = NodeType.sleepy_end_device;
        node.desc.manufacturer_code = 0x115F;
        node.desc.mac_capabilities = 0x80;
        node.desc.server_capabilities = 0x0A;
        node.desc.stack_compliance_revision = 21;
        node.desc.max_nsdu = 82;
        node.desc.max_asdu_in = 300;
        node.desc.max_asdu_out = 301;
        node.power.current_mode = CurrentPowerMode.rx_on_during_periodic_intervals;
        node.power.available_sources = 4;
        node.power.current_source = 4;
        node.power.batt_level = 90;
        node.tuya_datapoints.insert(ubyte(7), Variant(21.5));
        foreach (ref ep; node.endpoints.values)
        {
            ep.profile_id = 0x0104;
            ep.device_id = 0x0402;
            ep.device_version = 1;
            ep.out_clusters ~= ushort(0x0019);
            ep.out_clusters ~= ushort(0x0500);
        }
        zigbee.attach_node(eui, 0x1a62, 0x5c82);
        writeln("DUMP BEGIN");
        writeln(run("/protocol/zigbee/describe porch")[]);
        writeln("DUMP END");
        zigbee.detach_node(0x1a62, 0x5c82);
        node.name = String();
    }
''')
open(p,'w').write(s)
