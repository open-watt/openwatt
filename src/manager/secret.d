module manager.secret;

import urt.array;
import urt.crypto.ecdh : ecdh_p256_compute_shared;
import urt.crypto.pki;
import urt.encoding : hex_decode;
import urt.lifetime;
import urt.log;
import urt.map;
import urt.mem;
import urt.rand;
import urt.result;
import urt.string;

import manager.base;
import manager.features;

static if (has!"fs")
{
    import manager.config_revision : ConfigRevisions, RevisionCompletion, load_config_revision, save_config_revision;
    import manager.fs : FileTransfer, load_file, missing, save_file;
}

nothrow @nogc:


enum HashFunction
{
    plain_text,
    sha1,
    sha256,
    // TODO: how about some real password KDF? Argon2id/scrypt/bcrypt?
}

enum SecretKind : ubyte
{
    password,
    ec_p256,
    // TODO: ec_p384, rsa_2048, x509_cert+key, api_token, ...
}

final class Secret : BaseObject
{
nothrow @nogc:

    enum type_name = "secret";
    enum path = "/secret";
    enum collection_id = CollectionType.secret;

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!Secret, id, flags);
    }

    ~this()
    {
        static if (has!"ecdsa")
            clear_key();
    }

    // Properties...

    SecretKind kind() const pure
        => _kind;
    void kind(SecretKind value)
    {
        if (_kind != value)
        {
            static if (has!"ecdsa")
                if (_kind == SecretKind.ec_p256)
                    clear_key();
            _kind = value;
            static if (has!"ecdsa")
                maybe_load_key();
        }
        mark_set!(typeof(this), "kind")();
    }

    static if (has!"ecdsa")
    ref const(String) key_file() const pure
        => _key_file;
    static if (has!"ecdsa")
    void key_file(String value)
    {
        if (value != _key_file)
        {
            _key_file = value.move;
            if (_key_file.empty)
                clear_key();
            else
                maybe_load_key();
        }
        mark_set!(typeof(this), "key_file")();
    }

    static if (has!"ecdsa")
        alias Properties = AliasSeq!(Prop!("kind", kind),
                                     Prop!("key_file", key_file),
                                     Prop!("password", password),
                                     Prop!("algorithm", algorithm),
                                     Prop!("services", services));
    else
        alias Properties = AliasSeq!(Prop!("kind", kind),
                                     Prop!("password", password),
                                     Prop!("algorithm", algorithm),
                                     Prop!("services", services));

    const(char)[] password() const
    {
        if (_function == HashFunction.plain_text)
            return cast(char[])_hash[];
        if (_hash.empty)
            return null;

        import urt.mem.temp : talloc;
        import urt.string.ascii : hex_digits;

        const(char)[] algo = hash_function_name(_function);
        char[] buf = cast(char[])talloc(7 + algo.length + _salt.length*2 + _hash.length*2);
        size_t o = 0;
        buf[o .. o + 5] = "hash:"; o += 5;
        buf[o .. o + algo.length] = algo[]; o += algo.length;
        buf[o++] = ':';
        foreach (b; _salt[])
        {
            buf[o++] = hex_digits[b >> 4];
            buf[o++] = hex_digits[b & 0xF];
        }
        buf[o++] = ':';
        foreach (b; _hash[])
        {
            buf[o++] = hex_digits[b >> 4];
            buf[o++] = hex_digits[b & 0xF];
        }
        return buf[0 .. o];
    }
    void password(const(char)[] value)
    {
        if (try_set_mcf(value))
            return;
        set_password(cast(ubyte[])value, _function);
    }

    const(char)[] plaintext() const pure
    {
        if (_function == HashFunction.plain_text)
            return cast(const(char)[])_hash[];
        return cast(const(char)[])_plaintext[];
    }

    HashFunction algorithm() const pure
        => _function;
    void algorithm(HashFunction value)
    {
        if (_function == value)
        {
            mark_set!(typeof(this), "algorithm")();
            return;
        }
        if (_function == HashFunction.plain_text)
        {
            // we can re-hash a plaintext password
            set_password(_hash[], value);
        }
        else if (!_plaintext.empty)
        {
            Array!ubyte keep = _plaintext[];
            set_password(keep[], value);
        }
        else
        {
            _function = value;
            _salt[] = 0;
            _hash = null;
            mark_set!(typeof(this), [ "algorithm", "password" ])();
        }
    }

    const(char)[][] services() const
    {
        import urt.mem.temp : talloc_array;

        auto buf = talloc_array!(const(char)[])(_services.length);
        size_t n = 0;
        foreach (s; _services[])
        {
            if (s.value.enable)
                buf[n++] = s.key[];
        }
        return buf[0 .. n];
    }
    void services(String[] value)
    {
        // this is awkward because we want to preserve the profile mappings...

        // first we'll disbale all services
        foreach (ref s; _services.values)
            s.enable = false;
        // now we'll enable or add the new ones
        foreach (ref s; value)
        {
            if (Service* srv = _services.get(s))
                srv.enable = true;
            else
                _services.insert(s, Service(true, String()));
        }
        // any left disabled with no profile override are junk, and we can clean them up
        foreach (ref s; _services.values)
        {
            if (!s.enable && !s.profile)
            {
                // TODO: remove this item...
                //       can our map remove while iterating?
            }
        }
        mark_set!(typeof(this), "services")();
    }
    void services(ref Array!String value)
        => services(value[]);


    // TODO: profile specification
    //       support: profile=def_profile,l2tp:l2tp_profile,ppp:ppp_profile,wifi:wifi_profile
//    ref inout(String[]) profile() inout pure
//    {
//        // TODO, what should we return? an array of strings? a single comma-separated string?
//    }
//    const(char)[] profile(String[] value)
//    {
//        assert(false, "TODO");
//    }


    override bool validate() const
    {
        static if (has!"ecdsa")
            return _kind != SecretKind.ec_p256 || !_key_file.empty;
        else
            return _kind != SecretKind.ec_p256;
    }


    // API...

    bool allow_service(const(char)[] service, String* profile = null) const
    {
        bool get_profile(const(Service)* service)
        {
            if (profile)
                *profile = service.profile ? service.profile : _def_profile;
            return true;
        }

        const(Service)* s = service in _services;
        if (s && s.enable)
            return get_profile(s);

        // macro services...

        // TODO: maybe "vpn" isn't really good; it's more like "tunnel"?
        s = "vpn" in _services;
        if (s && s.enable) switch (service)
        {
            case "ppp":
            case "pppoe":
            case "ipsec":
            case "sstp":
            case "l2tp":
            case "pptp":
            case "ovpn":
            case "wireguard":
            case "eoip":
            case "gre":
            case "ipip":
                return get_profile(s);
            default:
                return false;
        }

        s = "admin" in _services;
        if (s && s.enable) switch (service)
        {
            case "cli":
            case "webadmin": // TODO: what is better service name for webadmin?
            case "api":
                return get_profile(s);
            default:
                return false;
        }

        s = "any" in _services;
        if (s && s.enable)
            return get_profile(s);

        return false;
    }

    bool validate_password(const(char)[] password) const
    {
        if (_function == HashFunction.plain_text)
            return _hash[] == cast(ubyte[])password;
        Array!ubyte hash = hash_password(cast(ubyte[])password, _salt[], _function);
        return hash[] == _hash[];
    }

    // 64-byte uncompressed public point (X || Y), no leading 0x04.
    // Returns empty slice if the key isn't loaded.
    static if (has!"ecdsa")
    const(ubyte)[] public_key_raw() const pure
    {
        if (_kind != SecretKind.ec_p256 || !_pubkey_cached)
            return null;
        return _pubkey_xy[];
    }

    // Sign a hash (typically SHA-256). Output is DER-encoded ECDSA signature.
    static if (has!"ecdsa")
    Result sign_hash(const(ubyte)[] hash, out Array!ubyte signature)
    {
        if (_kind != SecretKind.ec_p256 || !_keypair.valid)
            return InternalResult.invalid_parameter;
        return .sign_hash(_keypair, hash, signature);
    }

    // Compute ECDH-P256 shared secret with peer_xy (64-byte uncompressed point).
    // Writes 32 bytes of the shared X coordinate into shared_x.
    static if (has!"ecdsa")
    Result ecdh_compute_shared(const(ubyte)[] peer_xy, ubyte[] shared_x)
    {
        if (_kind != SecretKind.ec_p256 || !_keypair.valid || !_pubkey_cached)
            return InternalResult.invalid_parameter;
        return ecdh_p256_compute_shared(_privkey_d[], _pubkey_xy[], peer_xy, shared_x);
    }

private:
    struct Service
    {
        bool enable;
        String profile;
    }

    SecretKind _kind = SecretKind.password;

    HashFunction _function = HashFunction.plain_text; // TODO: not a great default! :P
    ubyte[16] _salt;
    Array!ubyte _hash;
    Array!ubyte _plaintext;     // retained for outbound use; persisted in the side store, never in config

    static if (has!"ecdsa")
    {
        KeyPair _keypair;
        ubyte[32] _privkey_d;
        ubyte[64] _pubkey_xy;
        bool _pubkey_cached;
    }

    static if (has!"ecdsa")
        String _key_file;

    static if (has!"ecdsa" && has!"fs")
        KeyFileJob* _key_job;

    Map!(String, Service) _services;
    String _def_profile;

    void set_password(ubyte[] password, HashFunction hash_function)
    {
        if (hash_function == HashFunction.plain_text)
        {
            _salt[] = 0;
            _plaintext = null;
        }
        else
        {
            for (size_t i = 0; i < 16; i += uint.sizeof)
                *cast(uint*)&_salt[i] = rand();
            // copy before _hash is replaced: the re-hash path passes a slice of the old _hash
            Array!ubyte keep = password[];
            _plaintext = keep.move;
        }
        _function = hash_function;
        _hash = hash_password(password, _salt[], hash_function);
        if (hash_function != HashFunction.plain_text)
            store_secret_material(_hash[], _plaintext[]);
        mark_set!(typeof(this), [ "password", "algorithm" ])();
    }

    bool try_set_mcf(const(char)[] value)
    {
        if (value.length < 6 || value[0 .. 5] != "hash:")
            return false;
        const(char)[] rest = value[5 .. $];
        size_t sep = 0;
        while (sep < rest.length && rest[sep] != ':')
            ++sep;
        if (sep == rest.length)
            return false;

        HashFunction fn;
        if (rest[0 .. sep] == hash_function_name(HashFunction.sha1))
            fn = HashFunction.sha1;
        else if (rest[0 .. sep] == hash_function_name(HashFunction.sha256))
            fn = HashFunction.sha256;
        else
            return false;

        rest = rest[sep + 1 .. $];
        sep = 0;
        while (sep < rest.length && rest[sep] != ':')
            ++sep;
        if (sep != _salt.length*2 || rest.length <= sep + 1)
            return false;

        ubyte[16] salt;
        Array!ubyte hash;
        hash.resize((rest.length - sep - 1) / 2);
        if (hex_decode(rest[0 .. sep], salt[]) != salt.length || hex_decode(rest[sep + 1 .. $], hash[]) != hash.length)
            return false;

        _function = fn;
        _salt = salt;
        _hash = hash.move;
        _plaintext = lookup_secret_material(_hash[]);
        mark_set!(typeof(this), [ "password", "algorithm" ])();
        return true;
    }

    static if (has!"ecdsa")
    void maybe_load_key()
    {
        if (_kind != SecretKind.ec_p256 || _key_file.empty)
            return;

        clear_key();

        static if (has!"fs")
        {
            KeyFileJob* job = alloc!KeyFileJob();
            if (job)
            {
                job.owner = this;
                job.path = _key_file[].make_string();
                job.io.callback = &KeyFileJob.loaded;
                job.io.user_data = job;
                _key_job = job;
                KeyFileJob.queue(job);
                return;
            }
            log.error("cannot read EC key file '", _key_file[], "'");
        }
        else
        {
            Array!ubyte exported;
            if (install_key(null, true, exported))
                log.warning("no filesystem to save EC key to '", _key_file[], "'; next restart will re-generate");
            secure_zero(exported[]);
        }
    }

    static if (has!"ecdsa")
    bool install_key(const(ubyte)[] stored, bool generate, ref Array!ubyte exported)
    {
        Result r;
        if (!generate)
        {
            r = import_private_key(stored, _keypair);
            if (r.failed)
            {
                log.error("failed to load EC key from '", _key_file[], "': ", r.system_code);
                return false;
            }
        }
        else
        {
            r = generate_keypair(_keypair);
            if (r.failed)
            {
                log.error("failed to generate EC keypair: ", r.system_code);
                return false;
            }
            r = export_private_key(_keypair, exported);
            if (r.failed)
            {
                log.error("failed to export newly-generated EC key: ", r.system_code);
                free_keypair(_keypair);
                return false;
            }
        }

        Array!ubyte x, y;
        r = export_public_key_raw(_keypair, x, y);
        if (r.failed || x.length != 32 || y.length != 32)
        {
            log.error("failed to export public key components");
            free_keypair(_keypair);
            return false;
        }
        _pubkey_xy[0 .. 32] = x[];
        _pubkey_xy[32 .. 64] = y[];

        ubyte[32] d = void;
        scope(exit) secure_zero(d[]);
        r = export_private_scalar(_keypair, d);
        if (r.failed)
        {
            log.error("failed to export private key scalar");
            free_keypair(_keypair);
            return false;
        }
        _privkey_d[] = d[];

        _pubkey_cached = true;
        return true;
    }

    static if (has!"ecdsa")
    void clear_key()
    {
        static if (has!"fs")
        {
            if (_key_job)
            {
                _key_job.owner = null;
                _key_job = null;
            }
        }
        if (_keypair.valid)
            free_keypair(_keypair);
        secure_zero(_privkey_d[]);
        _pubkey_xy[] = 0;
        _pubkey_cached = false;
    }
}


// Wipe key material. The volatile store keeps the optimiser from eliding a
// write to memory that is never read again, which a plain slice assignment
// permits.
void secure_zero(ubyte[] buffer)
{
    import core.volatile : volatileStore;

    foreach (ref b; buffer)
        volatileStore(&b, ubyte(0));
}


enum secret_store_file = "conf/secret.store";

Array!ubyte lookup_secret_material(const(ubyte)[] hash)
{
    String key = tconcat_hex(hash).make_string();
    if (Array!ubyte* p = key in g_secret_store)
    {
        Array!ubyte r = (*p)[];
        return r.move;
    }
    return Array!ubyte();
}

void store_secret_material(const(ubyte)[] hash, const(ubyte)[] plain)
{
    String key = tconcat_hex(hash).make_string();
    if (Array!ubyte* p = key in g_secret_store)
    {
        if ((*p)[] == plain[])
            return;
        *p = plain[];
    }
    else
    {
        Array!ubyte v = plain[];
        g_secret_store.insert(key.move, v.move);
    }
    g_secret_store_dirty = true;
    static if (has!"fs")
        write_secret_store();
}

static if (has!"fs")
{
    alias SecretStoreCompletion = void function(void* context, Result result) nothrow @nogc;

    // At boot, before any configuration runs; done follows the read.
    Result load_secret_store(SecretStoreCompletion done, void* context)
    {
        Result submitted = start_secret_io(&secret_store_loaded);
        if (submitted == Result.success)
            submitted = load_config_revision(*g_secret_io, secret_store_file);
        if (submitted != Result.success)
        {
            release_secret_io();
            log_error("secret", "cannot read '", secret_store_file, "'; secrets will not be saved this boot");
        }
        else
            wait_secret_store(done, context);
        return submitted;
    }

    // True when done follows once every change so far is written or the write fails; one waiter at a time.
    bool flush_secret_store(SecretStoreCompletion done, void* context, out Result result)
    {
        if (!g_secret_io && !g_secret_store_dirty)
            return false;
        result = InternalResult.failed;
        if (!g_secret_store_loaded)
            return false;
        write_secret_store();
        if (!g_secret_io)
            return false;
        wait_secret_store(done, context);
        return true;
    }
}

private:

__gshared Map!(String, Array!ubyte) g_secret_store;
__gshared bool g_secret_store_loaded;
__gshared bool g_secret_store_dirty;

static if (has!"fs")
{
    __gshared ConfigRevisions* g_secret_io;
    __gshared MutableString!0 g_secret_text;
    __gshared SecretStoreCompletion g_secret_waiter;
    __gshared void* g_secret_waiter_context;
}

const(char)[] tconcat_hex(const(ubyte)[] bytes)
{
    import urt.mem.temp : talloc;
    import urt.string.ascii : hex_digits;

    char[] buf = cast(char[])talloc(bytes.length*2);
    foreach (i, b; bytes)
    {
        buf[i*2] = hex_digits[b >> 4];
        buf[i*2 + 1] = hex_digits[b & 0xF];
    }
    return buf;
}

static if (has!"fs")
{
    void wait_secret_store(SecretStoreCompletion done, void* context)
    {
        assert(!g_secret_waiter);
        g_secret_waiter = done;
        g_secret_waiter_context = context;
    }

    void settle_secret_store(Result result)
    {
        SecretStoreCompletion done = g_secret_waiter;
        g_secret_waiter = null;
        if (done)
            done(g_secret_waiter_context, result);
    }

    Result start_secret_io(RevisionCompletion done)
    {
        g_secret_io = alloc!ConfigRevisions();
        if (!g_secret_io)
            return InternalResult.no_memory;
        g_secret_io.callback = done;
        return Result.success;
    }

    void release_secret_io()
    {
        free(g_secret_io);
        g_secret_io = null;
    }

    void secret_store_loaded(ref ConfigRevisions io)
    {
        Result result = io.result;
        if (!result)
            log_error("secret", "cannot read '", secret_store_file, "'; secrets will not be saved this boot");
        else
        {
            g_secret_store_loaded = true;
            const(char)[] text = io.data;
            while (!text.empty)
            {
                const(char)[] line = text.split!'\n';
                if (line.empty)
                    continue;
                const(char)[] key = line.split!':';
                if (key.empty || line.empty || (line.length & 1))
                    continue;
                Array!ubyte plain;
                plain.resize(line.length / 2);
                if (hex_decode(line, plain[]) != plain.length)
                    continue;
                g_secret_store.insert(key.make_string(), plain.move);
            }
            free(io.data);
            io.data = null;
        }
        release_secret_io();
        settle_secret_store(result);
        write_secret_store();
    }

    void write_secret_store()
    {
        import urt.string.ascii : hex_digits;

        if (g_secret_io || !g_secret_store_dirty || !g_secret_store_loaded)
            return;
        g_secret_store_dirty = false;
        foreach (ref kvp; g_secret_store[])
        {
            g_secret_text.append(kvp.key[], ':');
            foreach (b; kvp.value[])
                g_secret_text.append(hex_digits[b >> 4], hex_digits[b & 0xF]);
            g_secret_text.append('\n');
        }
        Result submitted = start_secret_io(&secret_store_written);
        if (submitted == Result.success)
            submitted = save_config_revision(*g_secret_io, secret_store_file, g_secret_text[]);
        if (submitted != Result.success)
        {
            release_secret_io();
            secret_store_failed(submitted);
        }
    }

    void secret_store_written(ref ConfigRevisions io)
    {
        Result result = io.result;
        release_secret_io();
        if (!result)
            return secret_store_failed(result);
        secure_zero(cast(ubyte[])g_secret_text[]);
        g_secret_text.clear();
        if (g_secret_store_dirty)
            return write_secret_store();
        settle_secret_store(Result.success);
    }

    void secret_store_failed(Result result)
    {
        secure_zero(cast(ubyte[])g_secret_text[]);
        g_secret_text.clear();
        g_secret_store_dirty = true;
        log_warning("secret", "could not write '", secret_store_file, "'");
        settle_secret_store(result);
    }
}

version (ecdsa) version (fs)
{
    struct KeyFileJob
    {
    nothrow @nogc:
        @disable this(this);

        Secret owner;
        KeyFileJob* next;
        String path;
        Array!ubyte key;
        FileTransfer io;

        // One at a time, so a second Secret naming the same missing file reads the key the first one created.
        static void queue(KeyFileJob* job)
        {
            KeyFileJob** link = &g_key_jobs;
            while (*link)
                link = &(*link).next;
            *link = job;
            if (g_key_jobs is job)
                advance();
        }

        static void advance()
        {
            while (g_key_jobs)
            {
                Result submitted = load_file(g_key_jobs.io, g_key_jobs.path[]);
                if (submitted == Result.success || received(g_key_jobs, submitted))
                    return;
            }
        }

        static void loaded(ref FileTransfer io)
        {
            if (!received(cast(KeyFileJob*)io.user_data, io.result))
                advance();
        }

        static bool received(KeyFileJob* job, Result result)
        {
            Secret owner = job.owner;
            if (owner)
            {
                owner._key_job = null;
                // a key file that exists but can't be read must not be overwritten; that would discard an enrolled identity
                if (!result && !missing(result))
                    owner.log.error("failed to read EC key file '", job.path[], "'");
                else if (owner.install_key(cast(const(ubyte)[])job.io.data, !result, job.key) && job.key.length)
                {
                    wipe(job.io);
                    job.io.callback = &saved;
                    if (save_file(job.io, job.path[], job.key[]) == Result.success)
                        return true;
                    owner.log.warning("failed to save EC key to '", job.path[], "'; next restart will re-generate");
                }
            }
            release(job);
            return false;
        }

        static void saved(ref FileTransfer io)
        {
            auto job = cast(KeyFileJob*)io.user_data;
            if (!io.result)
                log_warning("secret", "failed to save EC key to '", job.path[], "': ", io.result.system_code, "; next restart will re-generate");
            release(job);
            advance();
        }

        static void wipe(ref FileTransfer io)
        {
            secure_zero(cast(ubyte[])io.data);
            free(io.data);
            io.data = null;
        }

        static void release(KeyFileJob* job)
        {
            g_key_jobs = job.next;
            wipe(job.io);
            secure_zero(job.key[]);
            free(job);
        }
    }

    __gshared KeyFileJob* g_key_jobs;
}

const(char)[] hash_function_name(HashFunction fn) pure
{
    final switch (fn)
    {
        case HashFunction.plain_text: return "plain";
        case HashFunction.sha1:       return "sha1";
        case HashFunction.sha256:     return "sha256";
    }
}

Array!ubyte hash_password(const ubyte[] password, const ubyte[] salt, HashFunction hash_function)
{
    import urt.digest.sha;

    Array!ubyte hash;
    switch (hash_function)
    {
        case HashFunction.plain_text:
            hash = password[];
            break;

        case HashFunction.sha1:
            SHA1Context ctx;
            sha_init(ctx);
            sha_update(ctx, salt[]);
            sha_update(ctx, password[]);
            hash = sha_finalise(ctx);
            break;

        case HashFunction.sha256:
            SHA256Context ctx;
            sha_init(ctx);
            sha_update(ctx, salt[]);
            sha_update(ctx, password[]);
            hash = sha_finalise(ctx);
            break;

        default:
            assert(false, "Unsupported hash function");
    }
    return hash;
}
