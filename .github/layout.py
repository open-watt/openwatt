def disjoint(kind, ranges):
    spans = sorted((start, start + size, name) for start, size, name in ranges if size)
    for start, end, name in spans:
        assert 0 <= start < end <= 2**32, (kind, name, start, end)
    for prev, cur in zip(spans, spans[1:]):
        assert prev[1] <= cur[0], (kind, prev, cur)


def check(segments, sections, page_size, chip='esp32c6'):
    base = 0x40000000 if chip == 'esp32p4' else 0x42000000
    pages = 1024 if chip == 'esp32p4' else 256
    ram = {'esp32c5':[(0x40800000,0x40860000)], 'esp32c6':[(0x40800000,0x40880000)],
           'esp32p4':[(0x4ff00000,0x4ff2bbd0),(0x4ff40000,0x4ffc0000)]}[chip]
    loads = [item for item in segments if item[0] == 'PT_LOAD']
    tls = [item for item in segments if item[0] == 'PT_TLS']
    assert loads and len(tls) <= 1
    assert not any(t in ('PT_INTERP', 'PT_DYNAMIC') for t, *_ in segments)
    for t, v, p, f, m in loads + tls:
        assert 0 <= f <= m, (t, f, m)
    # ESP-IDF maps text and read-only data into one address space.
    dummy = [x for x in sections if x[0] == ".flash_rodata_dummy"]
    if dummy:
        assert len(dummy) == 1
        _, start, reserve, _, nobits = dummy[0]
        text = next(x for x in sections if x[0] == ".flash.text")
        app = next(x for x in sections if x[0] == ".flash.appdesc")
        assert nobits and start == text[1] == base + 32, "dummy type or origin"
        assert start + reserve == app[1] and reserve == (text[2]+page_size-1)//page_size*page_size, "dummy size"
        matches = [i for i, (_, v, _, _, _) in enumerate(loads) if v == start]
        assert len(matches) == 2
        i, j = matches
        assert tuple(loads[i][3:]) == (text[2], text[2])
        _, v, p, f, m = loads[j]
        assert v == p and f >= reserve + app[2]
        loads[j] = ('PT_LOAD', v+reserve, p+reserve, f-reserve, m-reserve)
        sections = [x for x in sections if x[0] != ".flash_rodata_dummy"]
    disjoint('LMA', [(p, f, i) for i, (_, v, p, f, m) in enumerate(loads)])
    disjoint('VMA', [(v, m, i) for i, (_, v, p, f, m) in enumerate(loads)])
    disjoint('sections', [(v, size, name) for name, v, size, *_ in sections])
    assert any(name == '.flash.text' for name, *_ in sections)
    for name, v, size, flags, nobits in sections:
        end = v + size
        assert not name.startswith('.fini_array'), 'orphan fini_array'
        assert any(a <= v and end <= a + (m if nobits else f) for _, a, _, f, m in loads), ('load coverage', name)
        if name.startswith('.flash.'):
            assert base <= v and end <= base + pages * page_size, ('flash', name)
        if name.startswith(('.iram', '.dram')):
            assert any(low <= v and end <= high for low, high in ram), ('SRAM', name)
        if name == '.flash.tdata':
            assert flags & 1024 and not nobits, 'TLS flags'
        if flags & 1024:
            assert any(a <= v and end <= a + (m if nobits else f) for _, a, _, f, m in tls), ('TLS coverage', name)


def fixtures():
    a = 0x42000020
    b = a + 64
    loads = [('PT_LOAD', a, a, 32, 32), ('PT_LOAD', b, b, 8, 8), ('PT_TLS', b, b, 8, 8)]
    data = [('.flash.text', a, 32, 6, False), ('.flash.tdata', b, 8, 1027, False)]
    check(loads, data, 65536)
    alias = [loads[0], ('PT_LOAD', a, a, 65536+256, 65536+256)]
    padded = [data[0], ('.flash_rodata_dummy', a, 65536, 2, True), ('.flash.appdesc', a+65536, 256, 2, False)]
    check(alias, padded, 65536)
    for reason, seg, sec in [
        ('dummy type', alias, [data[0], ('.flash_rodata_dummy', a, 65536, 2, False), padded[2]]),
        ('dummy size', alias, [data[0], ('.flash_rodata_dummy', a, 65532, 2, True), padded[2]]),
        ('LMA', [loads[0], ('PT_LOAD', b, a+20, 8, 8), loads[2]], data),
        ('VMA', [('PT_LOAD', a, a, 32, 65), *loads[1:]], data),
        ('sections', loads, data+[('.extra', a+4, 8, 2, False)]),
        ('orphan fini_array', loads, [('.flash.text', a, 16, 6, False), ('.fini_array', a+16, 4, 3, False)]),
        ('TLS coverage', loads[:2], data),
        ('TLS flags', loads, [data[0], ('.flash.tdata', b, 8, 3, False)]),
        ('SRAM', loads, [data[0], ('.iram0.text', b, 8, 6, False)]),
        ('flash', [('PT_LOAD', 0x40801000, a, 8, 8)], [('.flash.text', 0x40801000, 8, 6, False)])
    ]:
        try:
            check(seg, sec, 65536)
        except AssertionError as error:
            assert reason in str(error), error
            print('rejected', reason)
        else:
            raise RuntimeError(reason)


if __name__ == '__main__':
    fixtures()

def verify_image(blob, expected, page_size, chip='esp32c6'):
    base = 0x40000000 if chip == 'esp32p4' else 0x42000000
    pages = 1024 if chip == 'esp32p4' else 256
    import hashlib
    import struct
    assert blob[0] == 0xe9 and blob[1] in range(1, 17)
    index = 24
    checksum = 0xef
    payloads = []
    for _ in range(blob[1]):
        addr, length = struct.unpack_from("<II", blob, index)
        index += 8
        data = blob[index:index+length]
        assert len(data) == length
        for byte in data:
            checksum ^= byte
        if addr:
            if base <= addr < base+pages*page_size:
                assert addr % page_size == index % page_size, 'MMU alignment'
            payloads.append((addr, data))
        index += length
    disjoint('image overlap', [(addr, len(data), i) for i,(addr,data) in enumerate(payloads)])
    index = (index + 16) & ~15
    assert blob[index-1] == checksum, 'image checksum'
    if blob[23]:
        assert hashlib.sha256(blob[:index]).digest() == blob[index:index+32], 'image digest'
    print('package spans', [(hex(a),len(d)) for a,d in payloads])
    ordered = sorted(payloads)
    for name, addr, content in expected:
        data = bytearray()
        for a,buf in ordered:
            offset = addr+len(data)-a
            if 0 <= offset < len(buf):
                data.extend(buf[offset:offset+len(content)-len(data)])
        assert len(data) == len(content), (name, hex(addr), len(data), len(content))
        # esptool inserts the ELF digest into the application descriptor.
        if name == '.flash.appdesc':
            assert data[:144] == content[:144] and data[176:] == content[176:], name
        else:
            assert data == content, name
    print('verified packaged sections', len(expected), 'loaded ranges', [(hex(a), len(d)) for a,d in payloads])


def image_tests():
    import struct
    header = bytes([0xe9, 2])+bytes(22)
    def fixture(second):
        return header+struct.pack('<II4sII4s',0x40800000,4,b'ABCD',second,4,b'ABCD')+bytes(15)+bytes([0xef])
    verify_image(fixture(0x40800004), [('data', 0x40800000, b'ABCD')], 65536)
    verify_image(fixture(0x40800004), [('split', 0x40800000, b'ABCDABCD')], 65536)
    for reason, second, content in [('data',0x40800008,b'ABCDABCD'),('image overlap',0x40800002,b'ABCD'),('data',0x40800004,b'ABCE')]:
        try:
            verify_image(fixture(second), [('data', 0x40800000, content)], 65536)
        except AssertionError as error:
            assert reason in str(error)
            print('rejected', reason)
        else:
            raise RuntimeError(reason)


if __name__ == '__main__':
    image_tests()
