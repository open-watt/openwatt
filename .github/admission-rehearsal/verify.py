"""Independent verification on an already exclusively held spare ASH stream.
Caller sets read timeout <=0.1s, finite write timeout. No port discovery or opening.
"""
from binascii import crc_hqx
from time import monotonic

def require(x):
    if not x: raise ValueError("off-network state not verified")

def randomize(data):
    r=0x42
    out=bytearray()
    for b in data:
        out.append(b^r)
        r=(r>>1)^(0xb8 if r&1 else 0)
    return bytes(out)

def packet(data):
    out=bytearray()
    for b in data+crc_hqx(data,65535).to_bytes(2,'big'):
        if b in (17,19,24,26,125,126):
            out.append(125)
            b^=32
        out.append(b)
    return bytes(out)+b'~'

def frame(port,deadline):
    raw=bytearray()
    escaped=False
    while monotonic()<deadline and len(raw)<140:
        part=port.read(1)
        if not part: continue
        b=part[0]
        if b==126:
            if not raw and not escaped: continue
            require(not escaped and len(raw)>=3 and crc_hqx(raw,65535)==0)
            return bytes(raw[:-2])
        if escaped:
            raw.append(b^32)
            escaped=False
        elif b==125: escaped=True
        elif b==26: raw.clear()
        else:
            require(b not in (17,19,24))
            raw.append(b)
    raise TimeoutError("no verified ASH response")

def verify(port):
    def send(data):
        require(port.write(data)==len(data))
    port.reset_input_buffer()
    send(b'\x1a'+packet(b'\xc0'))
    require(frame(port,monotonic()+4)==bytes.fromhex('c1020b'))
    def ask(n,command):
        send(packet(bytes([n*17])+randomize(command)))
        deadline=monotonic()+2
        response=frame(port,deadline)
        if response==bytes([0x81+n]): response=frame(port,deadline)
        require(response[0]==n*17+1)
        send(packet(bytes([0x81+n])))
        return randomize(response[1:])
    ver=ask(0,bytes.fromhex('0000000d'))
    require(len(ver)==7 and ver[:5]==bytes.fromhex('0080000d02'))
    for i in (1,2):
        state=ask(i,bytes([i,0,1,0x18,0]))
        require(state==bytes([i,0x80,1,0x18,0,0]))
    return "RSTACK software reset, EZSP v13, NO_NETWORK twice"
