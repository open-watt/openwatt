import re, sys
level = int(sys.argv[1])
root = 'third_party/urt/src/urt/driver/'
keep_out = {
    'mt7621/ethernet.d': ['bool eth_hw_close(', 'bool port_enable(', 'bool switch_join(', 'void set_link('],
    'mt7621/fault.d': ['void put_reg('],
    'qualcomm/ethernet.d': ['bool eth_hw_close(', 'void connect_ports(', 'void set_link('],
    'ipq4018/ess.d': ['void ess_join_ports(', 'void ess_block_ports('],
}
small = {
    'mt7621/ethernet.d': ['bool eth_hw_open(', 'bool eth_hw_close(', 'bool port_enable(', 'bool switch_join(', 'bool switch_apply(', 'bool switch_init(', 'void set_link('],
    'qualcomm/ethernet.d': ['bool eth_hw_open(', 'bool eth_hw_close(', 'void connect_ports(', 'bool apply_groups(', 'void set_link('],
    'ipq4018/ess.d': ['void ess_join_ports(', 'void ess_block_ports(', 'bool ess_init(', 'bool ess_flush_addresses('],
}
def mark(table, text, head=''):
    for name, funcs in table.items():
        s = open(root + name, newline='').read()
        for f in funcs:
            s, n = re.subn('(?m)^' + re.escape(f), lambda m: text + '\n' + m.group(), s)
            assert n == 1, (name, f, n)
        if head:
            s = re.sub(r'(?m)^nothrow @nogc:', head + '\nnothrow @nogc:', s, count=1)
        open(root + name, 'w', newline='').write(s)
if level >= 2:
    mark(small, '@optStrategy("optsize")', 'import urt.attribute : optStrategy;')
if level >= 1:
    mark(keep_out, 'pragma(inline, false)')
