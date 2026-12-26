module router.iface.mstp;

version (mstp):

import urt.crc;
import urt.endian;
import urt.time;
import urt.rand : Rand, srand, rand;

nothrow @nogc:


enum MstpType : ubyte
{
    token, poll, reply, testRequest, testResponse, expectingReply, data, postponed,
    extendedRequest = 32, extendedData, ipv6
}

enum ubyte broadcast = 255;
enum maxPayload = 2032;
enum maxWire = 8 + maxPayload + 1 + maxPayload / 254 + 5;

struct MstpFrame
{
nothrow @nogc:
    MstpType type;
    ubyte destination;
    ubyte source;
    const(ubyte)[] payload;
    bool immediateReply;

    enum rtuCode = 65;
    enum rtuBase = 200;
    enum rtuMax = 39;
    enum rtuPayload = 256 - 6;

    version (modbus)
    {
        static size_t rtuSize(const(ubyte)[] wire) pure
        {
            // A meter can use the same vendor FC outside the reserved range.
            if (wire.length < 2 || (wire[0] && (wire[0] < rtuBase || wire[0] > rtuBase + rtuMax)) ||
                wire[1] < rtuCode || wire[1] > rtuCode + 6)
                return 0;
            if (wire[1] <= rtuCode + 2)
                return 5;
            if (wire.length < 4)
                return 6;
            // Never ask the stream to retain more than one complete RTU ADU.
            return wire[3] <= rtuPayload ? 6 + wire[3] : 0;
        }

        size_t encodeRTU(ubyte[] wire) const
        {
            if (type > MstpType.testResponse && type != MstpType.ipv6)
                return 0;
            if (immediateReply && (type != MstpType.ipv6 || destination == broadcast))
                return 0;
            bool fixed = type <= MstpType.reply;
            size_t end = fixed ? 3 : 4 + payload.length;
            if ((fixed && payload.length) || payload.length > rtuPayload || wire.length < end + 2 || source > rtuMax ||
                (destination != broadcast && destination > rtuMax))
                return 0;
            wire[0] = destination == broadcast ? 0 : cast(ubyte)(destination + rtuBase);
            wire[1] = cast(ubyte)(rtuCode + (immediateReply ? 6 : type == MstpType.ipv6 ? 5 : type));
            wire[2] = cast(ubyte)(source + rtuBase);
            if (!fixed)
            {
                wire[3] = cast(ubyte)payload.length;
                wire[4 .. end] = payload[];
            }
            wire[end .. end + 2] = calculate_crc!(Algorithm.crc16_modbus)(wire[0 .. end]).nativeToLittleEndian;
            return end + 2;
        }

        bool decodeRTU(const(ubyte)[] wire)
        {
            if (wire.length < 5 || wire.length > 256 || wire.length != rtuSize(wire) ||
                wire[2] < rtuBase || wire[2] > rtuBase + rtuMax || (wire[0] && (wire[0] < rtuBase || wire[0] > rtuBase + rtuMax)))
                return false;
            if (calculate_crc!(Algorithm.crc16_modbus)(wire[0 .. $ - 2]) != wire[$ - 2 .. $][0 .. 2].littleEndianToNative!ushort)
                return false;
            immediateReply = wire[1] == rtuCode + 6;
            if (immediateReply && !wire[0])
                return false;
            type = wire[1] >= rtuCode + 5 ? MstpType.ipv6 : cast(MstpType)(wire[1] - rtuCode);
            destination = wire[0] ? cast(ubyte)(wire[0] - rtuBase) : broadcast;
            source = cast(ubyte)(wire[2] - rtuBase);
            payload = type <= MstpType.reply ? null : wire[4 .. $ - 2];
            return true;
        }
    }

    size_t encodeLink(ubyte[] wire, bool native) const
    {
        version (modbus)
            if (!native)
                return encodeRTU(wire);
        return native ? encode(wire) : 0;
    }

    version (unittest)
    bool decodeLink(ubyte[] wire, bool native)
    {
        version (modbus)
            if (!native)
                return decodeRTU(wire);
        return native && decode(wire);
    }

    size_t encode(ubyte[] wire) const
    {
        if (immediateReply || wire.length < 8 || source == broadcast || payload.length > maxPayload || (type <= MstpType.reply && payload.length))
            return 0;
        size_t length = payload.length;
        if (type >= 32 && type <= 127)
        {
            if (!length || wire.length < 14)
                return 0;
            size_t n = stuff(payload, wire[8 .. $ - 5]);
            if (!n)
                return 0;
            auto check = crc32k(wire[8 .. 8 + n]).nativeToLittleEndian;
            if (stuff(check[], wire[8 + n .. $]) != 5)
                return 0;
            // Legacy receivers account for a two-byte trailer outside Length.
            length = n + 3;
            if (type == MstpType.ipv6 && length > 1509)
                return 0;
        }
        else if (length)
        {
            if (length > 501 || wire.length < 10 + length)
                return 0;
            wire[8 .. 8 + length] = payload[];
            wire[8 + length .. 10 + length] = dataCRC(payload).nativeToLittleEndian;
        }
        wire[0] = 0x55;
        wire[1] = 0xFF;
        wire[2] = type;
        wire[3] = destination;
        wire[4] = source;
        wire[5 .. 7] = nativeToBigEndian(cast(ushort)length);
        wire[7] = headerCRC(wire[2 .. 7]);
        return length ? length + 10 : 8;
    }

    // A complete frame is decoded in its receive buffer.
    bool decode(ubyte[] wire)
    {
        if (wire.length < 8 || frameSize(wire) != wire.length)
            return false;
        immediateReply = false;
        type = cast(MstpType)wire[2];
        destination = wire[3];
        source = wire[4];
        payload = null;
        if (wire.length == 8)
            return type < 32 || type > 127;
        if (type >= 32 && type <= 127)
        {
            if (wire.length < 15)
                return false;
            auto body = wire[8 .. $ - 5];
            uint check = crc32k(body);
            auto trailer = wire[$ - 5 .. $];
            if (unstuff(trailer) != 4 || check != trailer[0 .. 4].littleEndianToNative!uint)
                return false;
            size_t n = unstuff(body);
            if (!n || n > maxPayload)
                return false;
            payload = body[0 .. n];
            return true;
        }
        payload = wire[8 .. $ - 2];
        return dataCRC(payload) == wire[$ - 2 .. $][0 .. 2].littleEndianToNative!ushort;
    }
}

struct MstpReceiver
{
nothrow @nogc:
    enum Result { pending, invalid, complete }

    Result push(ubyte b, out MstpFrame frame)
    {
        if (!used && b != 0x55)
            return Result.pending;
        if (used == 1 && b != 0xFF)
        {
            used = b == 0x55 ? 1 : 0;
            return Result.pending;
        }
        buffer[used++] = b;
        if (used == 8)
        {
            expected = frameSize(buffer[0 .. 8]);
            if (!expected)
            {
                used = b == 0x55 ? 1 : 0;
                return Result.invalid;
            }
        }
        if (used < 8 || used < expected)
            return Result.pending;
        used = 0;
        return frame.decode(buffer[0 .. expected]) ? Result.complete : Result.invalid;
    }

    bool partial() const pure
        => used != 0;

    void reset()
    {
        used = 0;
    }

private:
    ubyte[maxWire] buffer;
    size_t used;
    size_t expected;
}

struct MstpManager
{
nothrow @nogc:
    enum Action { wait, control, data }
    enum State { idle, owner, polling, passing, answering, grant }

    State state;
    bool duplicate;
    ubyte station;
    ubyte successor;
    ubyte holder = broadcast;
    ubyte maximum;
    MonoTime quiet;

    void start(ubyte address, MonoTime now, ubyte maxMaster = 127, bool broadcastPoll = false)
    {
        assert(address <= maxMaster && maxMaster <= 127);
        this = MstpManager.init;
        station = successor = probe = address;
        maximum = maxMaster;
        discover = broadcastPoll;
        // Identical boards can have the same clock and process-wide seed.
        // Use the unique station number to select a separate PCG stream.
        if (discover)
            srand(now.ticks, station, joinRandom);
        nextProbe = now + aloneInterval.msecs;
        assert(!discover || maxMaster <= MstpFrame.rtuMax);
        quiet = now;
    }

    void activity(MonoTime now, ubyte source = broadcast)
    {
        if (source == successor)
            successorSeen = true;
        quiet = now;
        if (state == State.passing)
            state = State.idle;
    }

    void receiveWire(ref const MstpFrame frame, MonoTime now)
    {
        uint draw = discover && frame.type == MstpType.poll && frame.destination == broadcast
            ? rand(joinRandom) : 0;
        receive(frame, now, draw);
    }

    void receive(ref const MstpFrame frame, MonoTime now, uint random = 0)
    {
        activity(now, frame.source);
        if (frame.source == station)
        {
            duplicate = true;
            state = State.idle;
            return;
        }
        // After handing off, a delayed copy of the grant that started
        // this turn must not create a second owner. A direct pass back
        // from our successor is valid, even in a two-station ring.
        if (frame.type == MstpType.token && frame.destination == station &&
            frame.source == grantedBy && frame.source != successor && handedOff)
        {
            // activity() tentatively ended the retry on the first byte.
            if (!successorSeen && state == State.idle)
                state = State.passing;
            return;
        }
        // A repeat grant cannot refresh an already occupied turn. A
        // conflicting transfer cancels a pending discovery announcement.
        if (frame.type == MstpType.token)
        {
            if (state == State.owner && frame.destination == station)
                return;
            if (frame.source == successor || frame.destination == station)
                handedOff = false;
            announce = false;
            joinEnd = MonoTime.init;
        }
        if (discover && frame.source <= maximum && frame.source != station)
        {
            if (frame.type == MstpType.poll && frame.destination == broadcast)
            {
                holder = frame.source;
                peers |= 1UL << frame.source;
                // A sole remaining owner can only signal turns by polling.
                if (member && !activeRing)
                    missedTurn();
                answer = frame.source;
                joinEnd = now + joinWindow;
                // Everyone observes the same deadline. An active ring has
                // frequent handoffs, so it can afford less frequent probes.
                nextProbe = now + (activeRing ? activeInterval : aloneInterval).msecs;
                activeRing = false;
                // An unacknowledged announcement may have collided. Skip
                // at most one probe before trying another random slot.
                announce = !member && (!unconfirmed || skipped || !(random & 0x80));
                skipped = !member && !announce;
                // The random slot is the earliest start. Late wakeups can
                // still use idle time before the shared window closes.
                respondAt = now + (2 + 3 * (random % slotCount)).msecs;
                state = State.idle;
                return;
            }
            if (frame.type == MstpType.reply)
            {
                if (now < joinEnd && frame.destination == answer)
                    peers |= 1UL << frame.source;
                return;
            }
            if (frame.type == MstpType.token)
            {
                holder = frame.destination;
                peers |= 1UL << frame.source;
                if (frame.destination <= maximum && frame.destination != station)
                    peers |= 1UL << frame.destination;
                activeRing = true;
                if (frame.destination == station)
                {
                    member = true;
                    unconfirmed = skipped = false;
                    misses = 0;
                }
                else if (member && frame.destination <= maximum && frame.source != frame.destination)
                {
                    // Count crossings of our slot, including wraparound.
                    // Consecutive copies of a handoff are retries.
                    bool crosses = frame.source < frame.destination
                        ? frame.source < station && station < frame.destination
                        : frame.source < station || station < frame.destination;
                    if (crosses && previous != frame.source)
                        missedTurn();
                }
                previous = frame.destination == station ? 255 : frame.source;
            }
        }
        if (state == State.polling && frame.type == MstpType.reply && frame.destination == station && frame.source == probe)
        {
            successor = probe;
            probe = station;
            maintenance = 0;
            sole = false;
            state = State.grant;
            return;
        }
        state = State.idle;
        if (frame.destination != station || frame.source == station || frame.source > maximum)
            return;
        if (!discover && frame.type == MstpType.poll)
        {
            answer = frame.source;
            state = State.answering;
        }
        else if (frame.type == MstpType.token)
        {
            grantedBy = frame.source;
            sole = false;
            state = State.owner;
            spent = false;
        }
    }

    void sent(MonoTime end)
    {
        quiet = end;
        if (state == State.passing)
        {
            successorSeen = false;
            // A successor can be waiting for a reply long after our
            // retry interval. Only a new transfer or recovery ends this.
            handedOff = true;
        }
        if (discover && state == State.polling)
            joinEnd = end + joinWindow;
        if (state == State.owner)
            spent = true;
    }

    void failed(MonoTime now)
    {
        state = State.idle;
        quiet = now;
    }

    // Earliest reactor deadline. A receive event can supersede it.
    MonoTime nextWake(MonoTime now, bool pending) const
    {
        MonoTime gap = quiet + (discover ? 1750 : 350).usecs;
        if (discover && now < joinEnd)
        {
            if (!announce)
                return joinEnd;
            return respondAt > gap ? respondAt : gap;
        }
        final switch (state)
        {
            case State.idle:
                int silence = discover ? 1250 : 500;
                auto slot = quiet + (silence + 10 * station).msecs;
                if (now >= slot + 10.msecs)
                    return quiet + (silence + 10 * (maximum + 1)).msecs;
                return slot;
            case State.polling:
                if (discover)
                    return gap > joinEnd ? gap : joinEnd;
                goto case State.passing;
            case State.passing:
                return quiet + 20.msecs;
            case State.owner:
                if (discover && !pending)
                {
                    if (!peers)
                        return nextProbe;
                    if (successor < station && nextProbe > quiet + 10.msecs)
                        return quiet + 10.msecs;
                }
                if (sole && !pending)
                    return quiet + 5.msecs;
                return gap;
            case State.answering:
            case State.grant:
                return gap;
        }
    }

    Action step(MonoTime now, bool pending, out MstpFrame frame)
    {
        if (duplicate || now < quiet + (discover ? 1750 : 350).usecs)
            return Action.wait;
        frame.source = station;
        if (discover)
        {
            if (now < joinEnd)
            {
                if (announce && now >= respondAt)
                {
                    announce = false;
                    if (now + replyBudget > joinEnd)
                        return Action.wait;
                    unconfirmed = true;
                    frame.type = MstpType.reply;
                    frame.destination = answer;
                    return Action.control;
                }
                return Action.wait;
            }
            if (state == State.polling)
            {
                state = State.owner;
                spent = false;
            }
        }
        final switch (state)
        {
            case State.idle:
                // A lone RTU master can be quiet for a whole discovery period.
                int silence = discover ? 1250 : 500;
                MonoTime slot = quiet + (silence + 10 * station).msecs;
                if (now < slot)
                    return Action.wait;
                if (now >= slot + 10.msecs)
                {
                    if (now >= quiet + (silence + 10 * (maximum + 1)).msecs)
                        quiet = now;
                    return Action.wait;
                }
                handedOff = false;
                successor = station;
                sole = false;
                if (discover)
                    return openJoin(frame, now);
                return poll(frame, next(station));

            case State.answering:
                state = State.idle;
                if (now >= quiet + 15.msecs)
                    return Action.wait;
                frame.type = MstpType.reply;
                frame.destination = answer;
                return Action.control;

            case State.passing:
                if (now < quiet + 20.msecs)
                    return Action.wait;
                if (!retried)
                {
                    retried = true;
                    frame.destination = successor;
                    return Action.control;
                }
                handedOff = false;
                if (discover)
                {
                    peers &= ~(1UL << successor);
                    return openJoin(frame, now);
                }
                ubyte candidate = next(successor);
                successor = station;
                return poll(frame, candidate == station ? next(station) : candidate);

            case State.polling:
                if (now < quiet + 20.msecs)
                    return Action.wait;
                if (successor != station)
                    return pass(frame);
                if (!sole && next(probe) != station)
                    return poll(frame, next(probe));
                sole = true;
                maintenance = 0;
                spent = false;
                state = State.owner;
                break;

            case State.grant:
                return pass(frame);

            case State.owner:
                break;
        }

        if (discover)
        {
            if (now >= nextProbe)
                return openJoin(frame, now);
            successor = station;
            if (peers)
            {
                do
                    successor = next(successor);
                while (successor != station && !(peers & (1UL << successor)));
            }
            if (pending && (!spent || successor == station))
                return Action.data;
            if (successor == station || (!pending && successor < station && now < quiet + 10.msecs))
                return Action.wait;
            return pass(frame);
        }
        if (!spent && pending)
            return Action.data;
        if (successor == station && !sole)
            return poll(frame, next(station));
        if (++maintenance >= 50)
        {
            maintenance = 0;
            if (next(probe) != successor)
                return poll(frame, next(probe));
            probe = station;
            if (sole)
                return poll(frame, next(station));
        }
        if (sole)
        {
            spent = false;
            quiet = now;
            return Action.wait;
        }
        return pass(frame);
    }

private:
    enum joinWindow = 26.msecs;
    enum slotCount = 8;
    // Five bytes at 115200 with up to 12 bits each, then an RTU gap.
    enum replyBudget = (521 + 1750).usecs;
    enum activeInterval = 2500;
    enum aloneInterval = 1000;

    Rand joinRandom;
    ulong peers;
    MonoTime joinEnd;
    MonoTime respondAt;
    MonoTime nextProbe;
    bool discover;
    bool announce;
    bool unconfirmed;
    bool skipped;
    bool member;
    bool activeRing;
    ubyte previous = 255;
    ubyte grantedBy = broadcast;
    bool handedOff;
    bool successorSeen;
    ubyte misses;

    void missedTurn()
    {
        if (++misses == 2)
        {
            member = false;
            misses = 0;
        }
    }

    ubyte probe;
    ubyte answer;
    ubyte maintenance;
    bool sole;
    bool spent;
    bool retried;

    ubyte next(ubyte address) const pure
        => address == maximum ? 0 : cast(ubyte)(address + 1);

    Action openJoin(ref MstpFrame frame, MonoTime now)
    {
        frame.type = MstpType.poll;
        frame.destination = broadcast;
        answer = holder = station;
        joinEnd = now + joinWindow;
        nextProbe = now + (peers && activeRing ? activeInterval : aloneInterval).msecs;
        activeRing = false;
        member = true;
        misses = 0;
        announce = false;
        state = State.polling;
        return Action.control;
    }

    Action pass(ref MstpFrame frame)
    {
        frame.type = MstpType.token;
        frame.destination = successor;
        holder = successor;
        retried = false;
        activeRing = discover;
        state = State.passing;
        return Action.control;
    }

    Action poll(ref MstpFrame frame, ubyte address)
    {
        frame.type = MstpType.poll;
        frame.destination = probe = address;
        state = State.polling;
        return Action.control;
    }
}

version (sixlowpan)
{
    import router.iface.packet;
    import router.iface.sixlowpan;

    // One outbound datagram. Only the token holder may start a series.
    struct MstpIP
    {
    nothrow @nogc:
        LowpanReceiver receiver;
        static immutable LowpanContexts contexts = LowpanContexts.init;
        Packet* queued;
        Packet* held;
        bool retried;
        size_t offset;
        // The high bit marks the frame completing the transfer, including
        // a selective repair. Only that frame carries the datagram CRC32K.
        enum finalBit = 0x8000;
        enum roomRTU = MstpFrame.rtuPayload - 2 - 4;
        enum stride = (roomRTU - 5) & ~7;
        ushort tag;
        ushort transfer;
        ushort replyTransfer;
        uint checksum;
        size_t firstEnd;
        ubyte retryMask;
        ubyte repairs;
        version (modbus)
        {
            ushort[MstpFrame.rtuMax + 1] lastTransfer;
            uint[MstpFrame.rtuMax + 1] lastChecksum;
            MonoTime[MstpFrame.rtuMax + 1] lastDelivery;
        }
        ubyte destination;
        ubyte awaiting = broadcast;
        ubyte respondTo = broadcast;
        bool incomplete;
        bool deliveryFailed;
        MonoTime deadline;
        MonoTime expiry;
        bool preferPoll;
        ubyte[lowpan_mtu + 48] compressed;
        ubyte[lowpan_mtu + 80] wire;

        void reset()
        {
            receiver.reset();
            packet_free(queued);
            packet_free(held);
            this = MstpIP.init;
        }

        static ubyte[2] link(ubyte station, bool native) pure
        {
            ubyte[2] address;
            address[1] = native || station == broadcast ? station : cast(ubyte)(MstpFrame.rtuBase + station);
            return address;
        }

        bool enqueue(Packet* packet, bool native)
        {
            if (queued || held || packet.length < 40 || packet.length > lowpan_mtu)
                return false;
            const bytes = cast(const(ubyte)[])packet.data;
            if (bytes[0] >> 4 != 6)
                return false;
            destination = broadcast;
            if (bytes[24] != 0xFF)
            {
                // Only directly mapped destinations until neighbor registration.
                static immutable ubyte[] prefix = [0, 0, 0, 0xFF, 0xFE, 0, 0];
                int unit = bytes[39] - (native ? 0 : MstpFrame.rtuBase);
                if (bytes[32 .. 39] != prefix || unit < 0 || unit > (native ? 127 : MstpFrame.rtuMax))
                    return false;
                destination = cast(ubyte)unit;
            }
            retried = false;
            queued = packet_keep(packet);
            repairs = 0;
            firstEnd = 0;
            if (!native)
            {
                checksum = crc32k(bytes);
                transfer = cast(ushort)(++tag & (finalBit - 1));
            }
            return queued !is null;
        }

        size_t encode(ubyte station, bool native, bool response, out size_t end)
        {
            auto src = link(station, native);
            auto dst = link(destination, native);
            const data = cast(const(ubyte)[])queued.data;
            end = offset;
            auto room = native ? compressed[] : compressed[2 .. 2 + roomRTU];
            size_t n = lowpan_frame(data, end, room, src[], dst[], contexts, tag, !native && destination != broadcast ? stride : 0);
            if (!n || ((native || response) && (offset || end != data.length)))
                return 0;
            if (!native)
            {
                ushort id = response ? replyTransfer : transfer;
                n += 2;
                if (end == data.length || (repairs && !(repairs & (repairs - 1))))
                {
                    id |= finalBit;
                    compressed[n .. n + 4] = checksum.nativeToLittleEndian;
                    n += 4;
                }
                compressed[0 .. 2] = id.nativeToBigEndian;
            }
            auto frame = MstpFrame(MstpType.ipv6, destination, station, compressed[0 .. n]);
            frame.immediateReply = response;
            return frame.encodeLink(wire[], native);
        }

        void sent(size_t end, MonoTime finish, bool native, bool response, uint timeout)
        {
            if (!offset)
                firstEnd = end;
            offset = end;
            if (repairs)
            {
                repairs &= repairs - 1;
                if (repairs)
                {
                    offset = firstOffset(repairs);
                    return;
                }
            }
            else if (offset < queued.length)
                return;
            if (!native && !response && destination != broadcast)
            {
                awaiting = destination;
                deadline = finish + timeout.msecs;
                held = queued;
            }
            else
                packet_free(queued);
            queued = null;
            offset = 0;
            preferPoll = true;
            respondTo = broadcast;
        }

        static size_t firstOffset(ubyte mask) pure
        {
            size_t start;
            while (mask && !(mask & 1))
            {
                start += stride;
                mask >>= 1;
            }
            return start;
        }

        // Keep the fragment tag on a selective repair. A whole retry uses
        // a new fragment tag but the same transfer number for deduplication.
        void complete(bool accepted, ubyte missing = 0)
        {
            awaiting = broadcast;
            deliveryFailed = false;
            if (!accepted && !retried && held)
            {
                queued = held;
                retried = true;
                repairs = missing;
                offset = firstOffset(repairs);
                if (!repairs)
                    ++tag;
            }
            else
            {
                deliveryFailed = !accepted;
                packet_free(held);
            }
            held = null;
        }

        version (modbus)
        bool damagedTail(const(ubyte)[] adu, ubyte station, ubyte holder, MonoTime now, uint timeout)
        {
            if (holder > MstpFrame.rtuMax || holder == station || awaiting != broadcast ||
                respondTo != broadcast || adu.length < 18 || adu.length != MstpFrame.rtuSize(adu) ||
                adu[0] != station + MstpFrame.rtuBase || adu[1] != MstpFrame.rtuCode + 5 ||
                adu[2] != holder + MstpFrame.rtuBase)
                return false;
            auto src = link(holder, false);
            auto dst = link(station, false);
            ushort tailTag = adu[8 .. 10].bigEndianToNative!ushort;
            ubyte mask = receiver.missing_tail(adu[6 .. $ - 6], src[], dst[], now);
            if (!mask || adu[4 .. 6].bigEndianToNative!ushort != (tailTag | finalBit))
                return false;
            // Address the previously observed holder, never an unchecked source.
            replyTransfer = cast(ushort)(tailTag & (finalBit - 1));
            retryMask = mask;
            respondTo = holder;
            incomplete = true;
            deadline = now + timeout.msecs;
            return true;
        }

        // FC71 echoes the transfer number. One extra byte requests a
        // bitmap of missing ranges, or zero for a whole retry.
        size_t encodeStatus(ubyte station)
        {
            if (respondTo == broadcast)
                return 0;
            compressed[0 .. 2] = replyTransfer.nativeToBigEndian;
            compressed[2] = retryMask;
            auto ack = MstpFrame(MstpType.ipv6, respondTo, station, compressed[0 .. incomplete ? 3 : 2], true);
            return ack.encodeLink(wire[], false);
        }

        Packet* receive(ref const MstpFrame frame, ubyte station, bool native, MonoTime now, uint timeout)
        {
            deliveryFailed = false;
            if (frame.destination != station && frame.destination != broadcast)
                return null;
            bool response = awaiting != broadcast;
            if (response != frame.immediateReply || (!native && frame.source > MstpFrame.rtuMax))
                return null;
            const(ubyte)[] payload = frame.payload;
            if (response)
            {
                if (native || now >= deadline || frame.source != awaiting || frame.destination != station)
                    return null;
                if (payload.length == 2 || payload.length == 3)
                {
                    if (payload[0 .. 2].bigEndianToNative!ushort != transfer)
                        return null;
                    ubyte missing = payload.length == 3 ? payload[2] : 0;
                    if (missing && (!held || firstEnd == held.length ||
                        (missing >> ((held.length + stride - 1) / stride))))
                        return null;
                    complete(payload.length == 2, missing);
                    return null;
                }
            }
            ushort id;
            uint expected;
            bool terminal = native;
            if (!native)
            {
                if (payload.length <= 2 || payload.length > MstpFrame.rtuPayload)
                    return null;
                ushort control = payload[0 .. 2].bigEndianToNative!ushort;
                terminal = (control & finalBit) != 0;
                id = cast(ushort)(control & (finalBit - 1));
                if (response && (!terminal || id != transfer))
                    return null;
                payload = payload[2 .. $];
                if (terminal)
                {
                    if (payload.length <= 4)
                        return null;
                    expected = payload[$ - 4 .. $][0 .. 4].littleEndianToNative!uint;
                    payload = payload[0 .. $ - 4];
                }
            }
            if (!payload.length)
                return null;
            bool iphc = (payload[0] & 0xE0) == 0x60;
            if ((native || response) && !iphc)
                return null;
            if (!iphc && (payload.length < 4 || (payload[0] & 0xD8) != 0xC0 ||
                (payload[0 .. 2].bigEndianToNative!ushort & 0x7FF) > lowpan_mtu))
                return null;
            auto src = link(frame.source, native);
            auto dst = link(frame.destination, native);
            ubyte gap;
            bool unicast = !native && !response && frame.destination == station;
            Packet* packet = receiver.receive(payload, src[], dst[], contexts, unicast ? stride : 0, &gap);
            expiry = receiver.expire(now);
            if (packet && (!terminal || packet.length > lowpan_mtu || (!native && crc32k(cast(const(ubyte)[])packet.data) != expected)))
            {
                packet_free(packet);
                packet = null;
            }
            if (response && packet)
                complete(true);
            else if (unicast && terminal)
            {
                respondTo = frame.source;
                replyTransfer = id;
                incomplete = packet is null;
                retryMask = gap;
                deadline = now + timeout.msecs;
                version (modbus)
                {
                    if (packet)
                    {
                        ubyte peer = frame.source;
                        if (lastDelivery[peer] && now < lastDelivery[peer] + 60.seconds &&
                            lastTransfer[peer] == id && lastChecksum[peer] == expected)
                        {
                            // Re-ACK a retry whose earlier response was lost.
                            packet_free(packet);
                            return null;
                        }
                        lastDelivery[peer] = now;
                        lastTransfer[peer] = id;
                        lastChecksum[peer] = expected;
                    }
                }
            }
            return packet;
        }
    }
}

private:

alias dataCRC = calculate_crc!(Algorithm.crc16_iso_hdlc);

ubyte headerCRC(const(ubyte)[] data) pure
{
    ubyte crc = 0xFF;
    foreach (b; data)
    {
        crc ^= b;
        foreach (_; 0 .. 8)
            crc = cast(ubyte)((crc >> 1) ^ ((crc & 1) ? 0x81 : 0));
    }
    return cast(ubyte)~crc;
}

uint crc32k(const(ubyte)[] data) pure
{
    uint crc = uint.max;
    foreach (b; data)
    {
        crc ^= b;
        foreach (_; 0 .. 8)
            crc = (crc >> 1) ^ ((crc & 1) ? 0xEB31D82Eu : 0);
    }
    return ~crc;
}

size_t frameSize(const(ubyte)[] wire) pure
{
    if (wire.length < 8 || wire[0] != 0x55 || wire[1] != 0xFF || wire[4] == broadcast || wire[7] != headerCRC(wire[2 .. 7]))
        return 0;
    ushort length = wire[5 .. 7].bigEndianToNative!ushort;
    if (wire[2] <= MstpType.reply && length)
        return 0;
    if (wire[2] == MstpType.ipv6 && length > 1509)
        return 0;
    bool extended = wire[2] >= 32 && wire[2] <= 127;
    if (extended ? length < 5 || length > maxWire - 10 : length > 501)
        return 0;
    return length ? length + 10 : 8;
}

// MS/TP masks COBS code and data octets to keep the first preamble byte off the wire.
size_t stuff(const(ubyte)[] input, ubyte[] output) pure
{
    size_t n;
    do
    {
        if (n == output.length)
            return 0;
        size_t code = n++;
        while (input.length && input[0] && n - code < 255)
        {
            if (n == output.length)
                return 0;
            output[n++] = cast(ubyte)(input[0] ^ 0x55);
            input = input[1 .. $];
        }
        output[code] = cast(ubyte)((n - code) ^ 0x55);
        if (!input.length)
            return n;
        if (n - code != 255)
            input = input[1 .. $];
    }
    while (true);
}

size_t unstuff(ubyte[] bytes) pure
{
    size_t n, i;
    while (i < bytes.length)
    {
        uint code = bytes[i++] ^ 0x55;
        if (!code || code - 1 > bytes.length - i)
            return 0;
        foreach (_; 1 .. code)
        {
            ubyte b = cast(ubyte)(bytes[i++] ^ 0x55);
            if (!b)
                return 0;
            bytes[n++] = b;
        }
        if (code != 255 && i < bytes.length)
            bytes[n++] = 0;
    }
    return n;
}

version (unittest)
{
    version (modbus)
        private immutable bool[] linkModes = [false, true];
    else
        private immutable bool[] linkModes = [true];
}

unittest
{
    // RFC 8163 Appendix D, including the ICMP echo payload pattern.
    ubyte[533] payload;
    static immutable ubyte[] prefix = [120, 214, 0, 58, 63, 0, 0, 0, 0, 0, 0, 0, 1, 0, 1, 128, 0, 120, 63, 46, 229, 0, 2, 228, 219, 232, 85, 59, 160, 4, 0];
    payload[0 .. prefix.length] = prefix[];
    foreach (i; prefix.length .. payload.length)
        payload[i] = cast(ubyte)(i - 23);
    MstpFrame tx = MstpFrame(MstpType.ipv6, 1, 2, payload[]);
    ubyte[maxWire] wire;
    size_t n = tx.encode(wire[]);
    assert(n == 547);
    assert(wire[0 .. 8] == [0x55, 0xFF, 34, 1, 2, 2, 25, 0x1C]);
    assert(crc32k(wire[8 .. n - 5]) == 0xE259729E);
    assert(wire[n - 5 .. n] == [0x50, 0xCB, 0x27, 0x0C, 0xB7]);
    MstpFrame rx;
    assert(rx.decode(wire[0 .. n]) && rx == tx);

    tx.type = MstpType.extendedData;
    ubyte[maxPayload] data;
    foreach (i, ref b; data)
        b = cast(ubyte)(i % 254 + 1);
    foreach (size; [1, 253, 254, 255, 508, 1280, 1500, maxPayload])
    {
        tx.payload = data[0 .. size];
        n = tx.encode(wire[]);
        assert(n && !tx.encode(wire[0 .. n - 1]));
        assert(tx.encode(wire[]) == n);
        wire[8] ^= 1;
        assert(!rx.decode(wire[0 .. n]));
        assert(tx.encode(wire[]) == n && rx.decode(wire[0 .. n]) && rx == tx);
    }
    tx.type = MstpType.testRequest;
    tx.payload = data[0 .. 501];
    assert(tx.encode(wire[]) == 511 && rx.decode(wire[0 .. 511]) && rx == tx);
    wire[7] ^= 1;
    assert(!rx.decode(wire[0 .. 511]));
    tx.type = MstpType.token;
    tx.payload = null;
    assert(tx.encode(wire[]) == 8 && rx.decode(wire[0 .. 8]) && rx == tx);
    version (modbus)
    {
        assert(!rx.decodeRTU(wire[0 .. 8]));
        assert(tx.encodeRTU(wire[]) == 5 && rx.decodeRTU(wire[0 .. 5]) && rx == tx);
        assert(wire[0] == 201 && wire[1] == 65 && wire[2] == 202 && !rx.decode(wire[0 .. 5]));
        tx.type = MstpType.ipv6;
        tx.payload = data[0 .. MstpFrame.rtuPayload];
        assert(tx.encodeRTU(wire[]) == 256);
        static immutable ubyte[] oversize = [200, 70, 201, 255];
        static immutable ubyte[] meter = [1, 65, 200, 0];
        assert(!MstpFrame.rtuSize(oversize) && !MstpFrame.rtuSize(meter));
        foreach (i; 0 .. 256)
            assert(!rx.decodeRTU(wire[0 .. i]));
        assert(rx.decodeRTU(wire[0 .. 256]) && rx == tx);
        wire[83] ^= 1;
        assert(!rx.decodeRTU(wire[0 .. 256]));
        tx.payload = data[0 .. MstpFrame.rtuPayload + 1];
        assert(!tx.encodeRTU(wire[]));
        tx.destination = broadcast;
        tx.payload = data[0 .. 8];
        assert(tx.encodeRTU(wire[]) == 14 && !wire[0] && wire[1] == 70);
        assert(rx.decodeRTU(wire[0 .. 14]) && rx == tx);
    }
}

unittest
{
    MstpReceiver stream;
    MstpFrame tx = MstpFrame(MstpType.poll, 7, 0);
    MstpFrame rx;
    ubyte[8] wire;
    assert(tx.encode(wire[]) == 8);
    foreach (b; [0, 255, 0x55, 0x55])
        assert(stream.push(cast(ubyte)b, rx) == MstpReceiver.Result.pending);
    foreach (b; wire[0 .. 7])
        assert(stream.push(b, rx) == MstpReceiver.Result.pending);
    assert(stream.push(cast(ubyte)(wire[7] ^ 1), rx) == MstpReceiver.Result.invalid);
    foreach (b; wire[0 .. 7])
        assert(stream.push(b, rx) == MstpReceiver.Result.pending);
    assert(stream.push(wire[7], rx) == MstpReceiver.Result.complete && rx == tx);
}

unittest
{
    alias Action = MstpManager.Action;
    foreach (rtu; [false, true])
    {
        MstpManager[3] bus;
        uint[3] queued = 4;
        auto time = get_time();
        foreach (i, ref node; bus)
        {
            node.start(cast(ubyte)i, time, 2, rtu);
            node.successor = cast(ubyte)((i + 1) % 3);
            node.peers = 7UL & ~(1UL << i);
        }
        auto grant = MstpFrame(MstpType.token, 0, 2);
        foreach (ref node; bus[0 .. 2])
            node.receiveWire(grant, time);
        foreach (turn; 0 .. 12)
        {
            size_t i = turn % 3;
            ref owner = bus[i];
            MstpFrame tx;
            time += 2.msecs;
            assert(queued[i] && owner.step(time, true, tx) == Action.data);
            --queued[i];
            owner.sent(time);
            // A repeat cannot replenish Max_Info_Frames during this turn.
            owner.receiveWire(grant, time + 1.msecs);
            time += 3.msecs;
            assert(owner.step(time, true, tx) == Action.control);
            assert(tx.type == MstpType.token && tx.destination == (i + 1) % 3);
            owner.sent(time);
            foreach (j, ref peer; bus)
                if (i != j)
                    peer.receiveWire(tx, time);
            // The old grant arrives after the token has left the station.
            owner.activity(time + 1.msecs);
            owner.receiveWire(grant, time + 1.msecs);
            assert(owner.state != MstpManager.State.owner);
            grant = tx;
        }
        foreach (remaining; queued)
            assert(!remaining);

        foreach (active; [false, true])
        {
            MstpManager a;
            a.start(0, time, 2, rtu);
            a.successor = 1;
            a.peers = 6;
            auto prior = MstpFrame(MstpType.token, 0, 2);
            a.receiveWire(prior, time);
            MstpFrame pass;
            assert(a.step(time + 2.msecs, false, pass) == Action.control);
            assert(pass.type == MstpType.token && pass.destination == 1);
            a.sent(time + 3.msecs);
            if (active)
            {
                auto info = MstpFrame(MstpType.expectingReply, 2, 1);
                a.receiveWire(info, time + 5.msecs);
            }
            a.activity(time + 7.msecs);
            a.receiveWire(prior, time + 7.msecs);
            assert(a.step(time + 10.msecs, true, pass) == Action.wait);
            if (active)
            {
                assert(a.step(time + 28.msecs, true, pass) == Action.wait);
                a.receiveWire(prior, time + 200.msecs);
                assert(a.step(time + 202.msecs, true, pass) == Action.wait);
                auto onward = MstpFrame(MstpType.token, 2, 1);
                a.receiveWire(onward, time + 260.msecs);
                a.receiveWire(prior, time + 263.msecs);
                assert(a.step(time + 265.msecs, true, pass) == Action.data);
            }
            else
            {
                assert(a.step(time + 28.msecs, true, pass) == Action.control);
                assert(pass.type == MstpType.token && pass.destination == 1);
            }
        }
        MstpManager pair;
        pair.start(0, time, 1, rtu);
        pair.successor = 1;
        auto back = MstpFrame(MstpType.token, 0, 1);
        pair.receiveWire(back, time);
        MstpFrame outFrame;
        assert(pair.step(time + 2.msecs, false, outFrame) == Action.control);
        pair.sent(time + 3.msecs);
        pair.receiveWire(back, time + 5.msecs);
        assert(pair.step(time + 7.msecs, true, outFrame) == Action.data);
    }
}

unittest
{
    alias Action = MstpManager.Action;
    foreach (native; linkModes)
    {
        MonoTime start = get_time();
        MstpManager[3] nodes;
        uint[3] opportunities;
        foreach (i, ref node; nodes)
            node.start(cast(ubyte)i, start, 3, !native);
        bool lost;
        foreach (tick; 0 .. 4000)
        {
            MonoTime now = start + tick.msecs;
            if (tick == 1800)
                nodes[2].start(2, now, 3, !native);
            foreach (i, ref node; nodes)
            {
                if (i == 2 && tick < 1800)
                    continue;
                MstpFrame frame;
                auto action = node.step(now, true, frame);
                if (action == Action.wait)
                    continue;
                if (action == Action.data)
                {
                    ++opportunities[i];
                    frame.type = MstpType.ipv6;
                    static immutable ubyte[] data = [0x78];
                    frame.payload = data;
                    frame.destination = 255;
                }
                if (!native && frame.type == MstpType.poll)
                    assert(frame.destination == broadcast);
                node.sent(now);
                if (!lost && frame.type == MstpType.token)
                {
                    lost = true;
                    break;
                }
                ubyte[16] bytes;
                size_t n = frame.encodeLink(bytes[], native);
                MstpFrame received;
                assert(n && received.decodeLink(bytes[0 .. n], native));
                foreach (j, ref other; nodes)
                    if (i != j && (j != 2 || tick >= 1800))
                        other.receive(received, now, cast(uint)j);
                break;
            }
        }
        assert(lost);
        foreach (count; opportunities)
            assert(count > 5);
        MstpFrame echo = MstpFrame(MstpType.token, 1, 0);
        nodes[0].receive(echo, start + 4100.msecs);
        assert(nodes[0].duplicate);
        assert(nodes[0].step(start + 4600.msecs, true, echo) == Action.wait);
    }
}

unittest
{
    alias Action = MstpManager.Action;
    foreach (privateRTU; [false, true])
    {
        MstpManager node;
        auto time = get_time();
        node.start(0, time, 3, privateRTU);
        auto token = MstpFrame(MstpType.token, 0, 2);
        MstpFrame tx;
        node.receiveWire(token, time);
        assert(node.step(time + 2.msecs, true, tx) == Action.data);
        node.sent(time + 3.msecs);
        node.receiveWire(token, time + 4.msecs);
        assert(node.step(time + 6.msecs, true, tx) == Action.control);
        assert(tx.type == (privateRTU ? MstpType.token : MstpType.poll));

        // A successor transmitted but disappeared before passing the token.
        node.start(0, time, 3, privateRTU);
        auto other = MstpFrame(MstpType.token, 1, 2);
        node.receiveWire(other, time);
        auto info = MstpFrame(MstpType.data, broadcast, 1);
        node.receiveWire(info, time + 5.msecs);
        auto recovery = time + (privateRTU ? 1255 : 505).msecs;
        assert(node.nextWake(time + 5.msecs, true) == recovery);
        assert(node.step(recovery - 1.usecs, true, tx) == Action.wait);
        assert(node.step(recovery, true, tx) == Action.control);
        assert(tx.type == MstpType.poll && tx.destination == (privateRTU ? broadcast : 1));
    }

    // Advance only to the earliest reactor alarm. No periodic tick should
    // be needed for discovery, wraparound, handoff, or a restarted station.
    foreach (privateRTU; [false, true])
    {
        auto t = get_time();
        MstpManager[3] bus;
        uint[3] sent;
        static immutable ubyte[3] ids = [0, 2, 3];
        foreach (i, ref manager; bus)
            manager.start(ids[i], t, 3, privateRTU);
        bool restarted;
        foreach (event; 0 .. 6000)
        {
            size_t first;
            auto alarm = bus[0].nextWake(t, true);
            foreach (i; 1 .. bus.length)
            {
                auto due = bus[i].nextWake(t, true);
                if (due < alarm)
                {
                    first = i;
                    alarm = due;
                }
            }
            assert(alarm >= t);
            t = alarm;
            MstpFrame message;
            auto action = bus[first].step(t, true, message);
            if (action == Action.wait)
            {
                assert(bus[first].nextWake(t, true) > t);
                continue;
            }
            if (action == Action.data)
            {
                sent[first]++;
                message.type = MstpType.data;
                message.destination = broadcast;
            }
            t += 700.usecs;
            bus[first].sent(t);
            foreach (i, ref manager; bus)
                if (i != first)
                    manager.receive(message, t, ids[i]);
            if (!restarted && first == 1 && sent[first] == 3 && action == Action.data)
            {
                restarted = true;
                bus[first].start(ids[first], t, 3, privateRTU);
                sent[] = 0;
            }
            if (restarted && sent[0] >= 5 && sent[1] >= 5 && sent[2] >= 5)
                break;
        }
        assert(restarted && sent[0] >= 5 && sent[1] >= 5 && sent[2] >= 5);
    }

    version (modbus)
    {
        // Synchronized starts on identical hardware must not lock two stations
        // into the same sequence of slot choices.
        MstpManager a, b;
        a.start(1, MonoTime.init, 3, true);
        b.start(2, MonoTime.init, 3, true);
        bool distinct;
        foreach (i; 0 .. 16)
            distinct |= (rand(a.joinRandom) % 8) != (rand(b.joinRandom) % 8);
        assert(distinct);

        MstpManager joining;
        MonoTime now = get_time();
        joining.start(1, now, MstpFrame.rtuMax, true);
        auto poll = MstpFrame(MstpType.poll, broadcast, 0);
        MstpFrame reply;
        joining.receive(poll, now, 0);
        assert(joining.step(now + 2.msecs, false, reply) == Action.control);
        ubyte[5] bytes;
        assert(reply.type == MstpType.reply && reply.encodeRTU(bytes[]) == 5);
        joining.sent(now + 5.msecs);

        now += 1000.msecs;
        joining.receive(poll, now, 0x80);
        assert(joining.step(now + 80.msecs, false, reply) == Action.wait);
        now += 1000.msecs;
        joining.receive(poll, now, 0x87);
        assert(joining.step(now + 2.msecs, false, reply) == Action.wait);
        assert(joining.step(now + 23.msecs, false, reply) == Action.control);

        auto grant = MstpFrame(MstpType.token, 1, 0);
        joining.receive(grant, now + 90.msecs);
        now += 1000.msecs;
        joining.receive(poll, now, 0);
        assert(joining.step(now + 2.msecs, false, reply) == Action.wait);

        auto skip = MstpFrame(MstpType.token, 2, 0);
        auto back = MstpFrame(MstpType.token, 0, 2);
        joining.receive(skip, now + 100.msecs);
        joining.receive(skip, now + 120.msecs);
        joining.receive(back, now + 140.msecs);
        now += 1000.msecs;
        joining.receive(poll, now);
        assert(joining.step(now + 2.msecs, false, reply) == Action.wait);
        joining.receive(skip, now + 100.msecs);
        now += 1000.msecs;
        joining.receive(poll, now);
        assert(joining.step(now + 2.msecs, true, reply) == Action.control);
        assert(reply.type == MstpType.reply);

        foreach (slot; 0 .. 8)
        {
            MstpManager candidate;
            candidate.start(1, now, 3, true);
            candidate.receive(poll, now, slot);
            auto due = now + (2 + 3 * slot).msecs;
            assert(candidate.nextWake(now, false) == due);
            assert(candidate.step(due - 1.usecs, false, reply) == Action.wait);
            assert(candidate.step(due, false, reply) == Action.control);
            assert(reply.type == MstpType.reply);
            assert(candidate.step(due + 2.msecs, false, reply) == Action.wait);
            candidate.start(1, now, 3, true);
            candidate.receive(poll, now, slot);
            assert(candidate.step(now + 23_729.usecs, false, reply) == Action.control);
            candidate.start(1, now, 3, true);
            candidate.receive(poll, now, slot);
            assert(candidate.step(now + 23_730.usecs, false, reply) == Action.wait);
            assert(candidate.step(now + 26.msecs, false, reply) == Action.wait);
        }

        // A late previous slot still leaves a full RTU gap before this start.
        MstpManager adjacent;
        adjacent.start(1, now, 3, true);
        adjacent.receive(poll, now, 7);
        auto prior = MstpFrame(MstpType.reply, 0, 2);
        adjacent.receive(prior, now + 21_170.usecs);
        assert(adjacent.step(now + 23.msecs, false, reply) == Action.control);
        assert(reply.type == MstpType.reply);

        // Wake after the next slot. Silence permits a late announcement.
        adjacent.start(1, now, 3, true);
        adjacent.receive(poll, now, 0);
        assert(adjacent.step(now + 6.msecs, false, reply) == Action.control);
        // If another station used that slot, wait out its trailing silence.
        adjacent.start(1, now, 3, true);
        adjacent.receive(poll, now, 0);
        adjacent.receive(prior, now + 5521.usecs);
        assert(adjacent.nextWake(now + 6.msecs, false) == now + 7271.usecs);
        assert(adjacent.step(now + 6.msecs, false, reply) == Action.wait);
        assert(adjacent.step(now + 7270.usecs, false, reply) == Action.wait);
        assert(adjacent.step(now + 7271.usecs, false, reply) == Action.control);
        assert(reply.type == MstpType.reply && reply.destination == 0);

        MstpManager owner;
        owner.start(0, now, 3, true);
        assert(owner.step(now + 500.msecs, false, reply) == Action.wait);
        now += 750.msecs;
        assert(owner.step(now + 500.msecs, false, reply) == Action.control);
        owner.sent(now + 500_521.usecs);
        auto join = MstpFrame(MstpType.reply, 0, 1);
        owner.receive(join, now + 510.msecs);
        assert(owner.step(now + 526_520.usecs, true, reply) == Action.wait);
        foreach (ms; [590, 611])
        {
            assert(owner.step(now + ms.msecs, false, reply) == Action.control);
            assert(reply == grant);
            owner.sent(now + ms.msecs);
        }
        assert(owner.step(now + 632.msecs, false, reply) == Action.control && reply == poll);
        assert(owner.step(now + 720.msecs, true, reply) == Action.data);
        owner.sent(now + 721.msecs);
        assert(owner.step(now + 1650.msecs, false, reply) == Action.control && reply == poll);
        owner.receive(prior, now + 1660.msecs);
        assert(owner.step(now + 1700.msecs, false, reply) == Action.control && reply == skip);
        owner.receive(back, now + 1800.msecs);
        assert(owner.step(now + 2650.msecs, false, reply) == Action.control && reply == poll);
        assert(owner.step(now + 2700.msecs, false, reply) == Action.control && reply == skip);
        owner.receive(back, now + 2750.msecs);
        assert(owner.step(now + 3700.msecs, false, reply) == Action.control && reply == skip);
        owner.receive(back, now + 5100.msecs);
        assert(owner.step(now + 5150.msecs, false, reply) == Action.control && reply == poll);
    }
}

version (sixlowpan)
unittest
{
    auto now = get_time();
    foreach (native; linkModes)
    foreach (multicast; [true, false])
    {
        MstpIP sender, receiver;
        scope (exit)
        {
            sender.reset();
            receiver.reset();
        }
        ubyte[lowpan_mtu + 1] oversized;
        oversized[0] = 0x60;
        oversized[24] = 0xFF;
        StackPacket tooBig;
        tooBig.init!LowpanFrame(oversized[]);
        assert(!sender.enqueue(&tooBig.packet, native));
        ubyte[lowpan_mtu] data;
        data[0] = 0x60;
        data[4 .. 6] = nativeToBigEndian(cast(ushort)(data.length - 40));
        data[6] = 58;
        data[7] = 64;
        data[8] = 0xFE;
        data[9] = 0x80;
        auto src = MstpIP.link(1, native);
        auto dst = MstpIP.link(0, native);
        lowpan_link_iid(data[16 .. 24], src[]);
        if (multicast)
        {
            data[24] = 0xFF;
            data[25] = 2;
            data[39] = 1;
        }
        else
        {
            data[24 .. 32] = data[8 .. 16];
            lowpan_link_iid(data[32 .. 40], dst[]);
        }
        foreach (i; 40 .. data.length)
            data[i] = cast(ubyte)i;
        StackPacket packet;
        packet.init!LowpanFrame(data[]);
        assert(sender.enqueue(&packet.packet, native));
        assert(!sender.enqueue(&packet.packet, native));
        uint frames;
        while (sender.queued)
        {
            ++frames;
            size_t end;
            size_t n = sender.encode(1, native, false, end);
            MstpFrame decoded;
            auto bytes = sender.wire[0 .. n];
            assert(n && decoded.decodeLink(bytes, native));
            assert(decoded.type == MstpType.ipv6 && decoded.destination == (multicast ? broadcast : 0));
            assert(native || bytes[0] == (multicast ? 0 : 200));
            if (!native && frames == 1)
            {
                // Change only the datagram size from 1280 to 1281.
                assert(bytes[7] == 0);
                bytes[7] = 1;
                assert(!receiver.receive(decoded, 0, false, now, 245) && !receiver.expiry);
                bytes[7] = 0;
            }
            sender.sent(end, now, native, false, 245);
            version (modbus)
            {
                if (!native && !multicast && !sender.queued && !sender.retried)
                {
                    // Seeing only the last fragment must produce a negative
                    // status, never a direct reply or a successful ACK.
                    MstpIP missing;
                    assert(!missing.receive(decoded, 0, false, now, 245));
                    assert(missing.incomplete && missing.encodeStatus(0) == 9);
                    MstpFrame nack;
                    assert(nack.decodeRTU(missing.wire[0 .. 9]));
                    scope (exit) missing.reset();
                    assert(nack.payload[2] == 0x1F);
                    // Damage the trailing CRC while retaining an identifiable
                    // final fragment. Wrong station, holder or tag must stay quiet.
                    bytes[$ - 1] ^= 1;
                    assert(!decoded.decodeRTU(bytes));
                    assert(!receiver.damagedTail(bytes, 2, 1, now, 245));
                    assert(!receiver.damagedTail(bytes, 0, 2, now, 245));
                    missing.respondTo = broadcast;
                    assert(!missing.damagedTail(bytes, 0, 1, now, 245));
                    bytes[9] ^= 1;
                    assert(!receiver.damagedTail(bytes, 0, 1, now, 245));
                    bytes[9] ^= 1;
                    assert(receiver.damagedTail(bytes, 0, 1, now, 245));
                    assert(receiver.incomplete && receiver.respondTo == 1);
                    receiver.respondTo = broadcast;
                    assert(receiver.retryMask == 0x20);
                    bytes[$ - 1] ^= 1;
                    assert(decoded.decodeRTU(bytes));
                }
            }
            Packet* got = receiver.receive(decoded, 0, native, now, 245);
            if (sender.queued)
            {
                assert(!got && receiver.respondTo == broadcast && sender.awaiting == broadcast);
                continue;
            }
            assert(got && cast(const(ubyte)[])got.data == data[]);
            packet_free(got);
        }
        assert(native ? frames == 1 : frames > 1);
        bool immediate = !native && !multicast;
        assert(receiver.respondTo == (immediate ? 1 : broadcast));
        assert(sender.awaiting == (immediate ? 0 : broadcast));
        if (immediate)
        {
            assert(!receiver.incomplete && receiver.encodeStatus(0) == 8);
            MstpFrame ack;
            assert(ack.decodeLink(receiver.wire[0 .. 8], false));
            assert(!sender.receive(ack, 1, false, now, 245));
            assert(!sender.deliveryFailed && sender.awaiting == broadcast && !sender.held);
            assert(sender.enqueue(&packet.packet, false));
            sender.sent(packet.packet.length, now, false, false, 245);
            sender.complete(false);
            assert(sender.queued && sender.retried);
            sender.sent(packet.packet.length, now, false, false, 245);
            sender.complete(false);
            assert(sender.deliveryFailed && !sender.queued && !sender.held);
            assert(sender.enqueue(&packet.packet, false));
            sender.sent(packet.packet.length, now, false, false, 245);
            data[8 .. 24] = data[24 .. 40];
            lowpan_link_iid(data[32 .. 40], src[]);
            data[4 .. 6] = nativeToBigEndian(cast(ushort)8);
            StackPacket response;
            response.init!LowpanFrame(data[0 .. 48]);
            assert(receiver.enqueue(&response.packet, false));
            size_t end;
            receiver.replyTransfer = sender.transfer;
            size_t n = receiver.encode(0, false, true, end);
            MstpFrame reply;
            assert(n && receiver.wire[1] == 71 && reply.decodeLink(receiver.wire[0 .. n], native));
            assert(!sender.receive(reply, 1, false, now + 246.msecs, 245));
            Packet* result = sender.receive(reply, 1, false, now + 5.msecs, 245);
            assert(result && sender.awaiting == broadcast && sender.respondTo == broadcast);
            packet_free(result);
            assert(!sender.receive(reply, 1, false, now + 6.msecs, 245));
        }
        static immutable ubyte[] invalid = [0xC0, 0x40, 0, 1, 0x60];
        auto fragment = MstpFrame(MstpType.ipv6, 0, 1, invalid);
        assert(!receiver.receive(fragment, 0, true, now, 245));
    }
}

version (sixlowpan)
version (modbus)
unittest
{
    // All nonempty loss sets for a six-piece transfer. Simulate a bad
    // RTU CRC on the tail when bit 5 is set. With no intact piece the
    // receiver stays silent and the sender must time out.
    enum badDatagram = 64;
    enum lostAck = 65;
    foreach (test; 1 .. lostAck + 1)
    {
        MstpIP tx, rx;
        scope (exit)
        {
            tx.reset();
            rx.reset();
        }
        auto now = get_time();
        ubyte[lowpan_mtu] bytes;
        bytes[0] = 0x60;
        bytes[4 .. 6] = nativeToBigEndian(cast(ushort)(bytes.length - 40));
        bytes[6] = 58;
        bytes[7] = 64;
        bytes[8] = bytes[24] = 0xFE;
        bytes[9] = bytes[25] = 0x80;
        auto src = MstpIP.link(1, false);
        auto dst = MstpIP.link(0, false);
        lowpan_link_iid(bytes[16 .. 24], src[]);
        lowpan_link_iid(bytes[32 .. 40], dst[]);
        foreach (i; 40 .. bytes.length)
            bytes[i] = cast(ubyte)i;
        StackPacket data;
        data.init!LowpanFrame(bytes[]);
        assert(tx.enqueue(&data.packet, false));
        uint delivered, count, repeated;
        ubyte lost, resent;
        while (tx.queued)
        {
            ++count;
            assert(count < 20);
            size_t end;
            size_t start = tx.offset;
            size_t n = tx.encode(1, false, false, end);
            assert(n && n <= 256);
            auto adu = tx.wire[0 .. n];
            bool terminal = end == bytes.length || (tx.repairs && !(tx.repairs & (tx.repairs - 1)));
            assert(((adu[4] & 0x80) != 0) == terminal);
            if (terminal)
                assert(adu[$ - 6 .. $ - 2][0 .. 4].littleEndianToNative!uint == crc32k(bytes[]));
            assert(adu[$ - 2 .. $][0 .. 2].littleEndianToNative!ushort == calculate_crc!(Algorithm.crc16_modbus)(adu[0 .. $ - 2]));
            tx.sent(end, now, false, false, 245);
            ubyte bit = cast(ubyte)(1 << (start / MstpIP.stride));
            if (tx.retried)
            {
                assert(!(resent & bit));
                resent |= bit;
                ++repeated;
            }
            MstpFrame frame;
            if (!tx.retried && test < badDatagram && (test & bit))
            {
                lost |= bit;
                adu[$ - 1] ^= 1;
                assert(!frame.decodeRTU(adu));
                bool requested = rx.damagedTail(adu, 0, 1, now, 245);
                if (tx.queued || test == 63)
                {
                    assert(!requested && rx.respondTo == broadcast);
                    if (!tx.queued)
                        tx.complete(false);
                    continue;
                }
                assert(requested);
            }
            else
            {
                if (count == 2 && test == badDatagram)
                {
                    // A changed data byte passing the outer CRC must still
                    // fail the independent, whole-datagram check.
                    adu[16] ^= 1;
                    adu[$ - 2 .. $] = calculate_crc!(Algorithm.crc16_modbus)(adu[0 .. $ - 2]).nativeToLittleEndian;
                }
                assert(frame.decodeRTU(adu));
                if (Packet* packet = rx.receive(frame, 0, false, now, 245))
                {
                    assert(cast(const(ubyte)[])packet.data == bytes[]);
                    ++delivered;
                    packet_free(packet);
                }
            }
            if (tx.queued)
            {
                assert(rx.respondTo == broadcast);
                continue;
            }
            assert(rx.respondTo == 1 && tx.awaiting == 0);
            if (!tx.retried && test != lostAck)
            {
                assert(rx.incomplete && !delivered);
                assert(rx.retryMask == lost && lost == (test < badDatagram ? test : 0));
            }
            else
                assert(!rx.incomplete && delivered == 1);
            size_t size = rx.encodeStatus(0);
            assert(frame.decodeRTU(rx.wire[0 .. size]));
            rx.respondTo = broadcast;
            if (!tx.retried && test == lostAck)
                tx.complete(false);
            else
            {
                if (size == 9)
                {
                    rx.wire[6] ^= 0x80;
                    assert(!tx.receive(frame, 1, false, now, 245) && tx.held);
                    rx.wire[6] ^= 0x80;
                }
                rx.wire[4] ^= 1;
                assert(!tx.receive(frame, 1, false, now, 245) && tx.held);
                rx.wire[4] ^= 1;
                assert(!tx.receive(frame, 1, false, now, 245) && !tx.held);
            }
        }
        assert(delivered == 1 && !tx.deliveryFailed);
        assert(repeated && resent == (lost ? lost : 0x3F));
    }
}
