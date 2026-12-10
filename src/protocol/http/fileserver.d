module protocol.http.fileserver;

version (http_files):

import urt.array;
import urt.encoding;
import urt.lifetime;
import urt.log;
import urt.mem;
import urt.mem.pagepool;
import urt.mem.temp : tconcat;
import urt.result : InternalResult, Result;
import urt.string;
import urt.time;

import manager;
import manager.base;
import manager.collection;
import manager.fs;

import protocol.http.message;
import protocol.http.server;

import router.stream;
import router.stream.file : FileProducer;

version (Tiny) {} else version = WebDAV;

nothrow @nogc:


enum FileServerAccess : ubyte
{
    read,   // HEAD/GET only
    write,  // + PUT/DELETE
    webdav, // + PROPFIND/MKCOL/COPY/MOVE and granted-but-unenforced locks
}


// Serves files from a filesystem directory beneath a URI root on an HTTPServer.
// A request for "<uri>/a/b.css" maps to "<root>/a/b.css"; a directory request
// (the URI root itself, or any path ending in '/') serves index.html / index.htm.
// The access property sets how far the mount goes beyond that: write adds PUT
// and DELETE, webdav upgrades it to a WebDAV server that filesystem clients
// (davfs2, rclone, Explorer, Finder) can mount.
final class FileServer : ActiveObject
{
    alias Properties = AliasSeq!(Prop!("http-server", http_server),
                                 Prop!("uri", uri),
                                 Prop!("root", root),
                                 Prop!("access", access),
                                 Prop!("auth-required", auth_required),
                                 Prop!("allowed-origin", allowed_origin));
nothrow @nogc:

    ~this() {}

    enum type_name = "fileserver";
    enum path = "/protocol/http/fileserver";
    enum collection_id = CollectionType.http_fileserver;

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!FileServer, id, flags);
    }

    inout(HTTPServer) http_server() inout
        => _server.get;
    void http_server(HTTPServer value)
    {
        if (_server.get is value)
            return;
        if (_registered)
        {
            if (HTTPServer old = _server.get)
            {
                remove_handlers(old);
                old.unsubscribe(&server_state_change);
            }
            _registered = false;
        }
        _server = value;
        mark_set!(typeof(this), "http-server")();
        restart();
    }

    const(char)[] uri() const pure
        => _uri[];
    void uri(const(char)[] value)
    {
        // normalise to a leading-slash, no-trailing-slash prefix; "/" becomes empty (serve whole tree)
        while (value.length && value[$-1] == '/')
            value = value[0 .. $-1];
        if (value.length == 0)
            _uri = String();
        else if (value[0] == '/')
            _uri = value.make_string();
        else
            _uri = tconcat("/", value).make_string();
        mark_set!(typeof(this), "uri")();
        restart();
    }

    const(char)[] root() const pure
        => _root[];
    void root(const(char)[] value)
    {
        _root = value.make_string();
        mark_set!(typeof(this), "root")();
        restart();
    }

    const(char)[] allowed_origin() const pure
        => _allowed_origin[];
    void allowed_origin(const(char)[] value)
    {
        _allowed_origin = value.make_string();
        mark_set!(typeof(this), "allowed-origin")();
    }

    FileServerAccess access() const pure
        => _access;
    void access(FileServerAccess value)
    {
        if (_access == value)
            return;
        _access = value;
        mark_set!(typeof(this), "access")();
        restart();
    }

    // Requests must carry Basic credentials naming a Secret that is allowed
    // the "http" service. Pair with TLS: Basic credentials are plaintext.
    bool auth_required() const pure
        => _auth_required;
    void auth_required(bool value)
    {
        _auth_required = value;
        mark_set!(typeof(this), "auth-required")();
    }

protected:

    // An empty root is the filesystem's own origin: the process working
    // directory on a host, or no name prefix at all on a flat store.
    override bool validate() const pure
        => _server.get !is null;

    override CompletionStatus startup()
    {
        HTTPServer server = _server.get;
        if (!server)
            return CompletionStatus.continue_;

        version (WebDAV) {} else
        {
            if (_access == FileServerAccess.webdav)
                writeWarning("fileserver: webdav is not in this build; serving read-write");
        }

        HTTPMethodSet methods = HTTPMethodSet.GET | HTTPMethodSet.HEAD | HTTPMethodSet.OPTIONS;
        if (_access >= FileServerAccess.write)
            methods |= HTTPMethodSet.DELETE;
        version (WebDAV)
        {
            if (_access == FileServerAccess.webdav)
                methods |= HTTPMethodSet.PROPFIND | HTTPMethodSet.MKCOL | HTTPMethodSet.COPY |
                           HTTPMethodSet.MOVE | HTTPMethodSet.LOCK | HTTPMethodSet.UNLOCK;
        }

        bool ok = server.add_uri_handler(methods, _uri[], &handle_request);
        if (ok && _access >= FileServerAccess.write)
        {
            // PUT is registered apart from the rest: it streams its body
            ok = server.add_uri_handler(HTTPMethod.PUT, _uri[], &begin_upload);
        }
        if (!ok)
        {
            remove_handlers(server);
            writeWarning("fileserver: failed to register handlers for uri '", _uri[], "' (prefix conflict?)");
            return CompletionStatus.error;
        }
        server.subscribe(&server_state_change);
        _registered = true;
        return CompletionStatus.complete;
    }

    override CompletionStatus shutdown()
    {
        while (!_replies.empty)
            _replies.popBack().orphan();

        if (_registered)
        {
            if (HTTPServer server = _server.get)
            {
                remove_handlers(server);
                server.unsubscribe(&server_state_change);
            }
            _registered = false;
        }
        return CompletionStatus.complete;
    }

private:
    // what a response sent after its handler returns needs of the request; one in flight when the mount stops loses
    // its connection and finishes its file work alone
    static struct Reply
    {
    nothrow @nogc:
        @disable this(this);

        FileServer owner;
        Stream stream;
        String origin;
        String target;
        const(char)[] claim;    // the path an upload writes
        void delegate() nothrow @nogc lost;
        HTTPVersion ver;
        bool head;

        this(FileServer owner, Stream stream, ref const HTTPMessage request)
        {
            this.owner = owner;
            this.stream = stream;
            origin = request.header("Origin");
            target = request.request_target;
            ver = request.http_version;
            head = request.method == HTTPMethod.HEAD;
        }

        bool live() const
            => owner !is null && stream !is null;

        void send(ushort code)
        {
            if (live)
                owner.send_status(this, code);
        }

        void attach()
        {
            stream.subscribe(&stream_state);
            owner._replies ~= &this;
        }

        void detach()
        {
            if (stream)
                stream.unsubscribe(&stream_state);
            if (owner)
                owner._replies.removeFirstSwapLast(&this);
        }

        void orphan()
        {
            owner = null;
            if (!stream)
                return;
            Stream s = stream;
            drop();
            s.destroy();
        }

    private:
        void stream_state(ActiveObject, StateSignal signal)
        {
            if (signal == StateSignal.offline)
                drop();
        }

        void drop()
        {
            stream.unsubscribe(&stream_state);
            stream = null;
            if (lost)
                lost();
        }
    }

    // GET and HEAD of a file, an index or a listing, and a plain DELETE; frees itself once its response is over
    static struct Fetch
    {
    nothrow @nogc:
        @disable this(this);

        this(FileServer owner, Stream stream, ref const HTTPMessage request, ref Array!char path)
        {
            reply = Reply(owner, stream, request);
            this.path = path.move;
            file.woken = &woken;
        }

        void open_file()
        {
            if (open(arm(Step.open), file.file, path[], FileOpenMode.ReadExisting, FileOpenFlags.Sequential) != Result.success)
                open_failed();
        }

        void next_index()
        {
            static immutable string[2] index_names = [ "index.html", "index.htm" ];
            if (index == 0)
            {
                if (path.length && path[$-1] != '/')
                    path ~= '/';
                base = path.length;
            }
            path.resize(base);
            if (index == index_names.length)
                return list();
            path ~= index_names[index++];
            open_file();
        }

        void list()
        {
            if (open(arm(Step.list), dir, path.length ? path[] : ".") != Result.success)
                finish(404);
        }

        void remove()
        {
            if (get_file_attributes(arm(Step.check), path[], attr) != Result.success)
                finish(404);
        }

        Reply reply;

    private:
        enum Step : ubyte { open, size, probe, list, entry, stat, check, erase, close }
        enum size_t listing_batch = 512;

        FileProducer file;
        Directory dir;
        DirEntry entry;
        FileAttributes attr;
        Array!char path;
        Array!char text;
        size_t sent;
        size_t base;
        Step step;
        ubyte index;
        bool listed;
        bool closed;
        bool idle;
        bool done;

        ref FileRequest arm(Step next) return
        {
            step = next;
            file.request.callback = &advance;
            file.request.user_data = &this;
            return file.request;
        }

        static void advance(ref FileRequest request)
        {
            auto f = cast(Fetch*)request.user_data;
            if (f.step == Step.close || f.done || !f.reply.stream)
                return f.wind_down();
            bool ok = request.result.succeeded;
            final switch (f.step)
            {
                case Step.open:
                    if (!ok)
                        return f.open_failed();
                    if (get_size(f.arm(Step.size), f.file.file, f.file.remaining) != Result.success)
                        return f.finish(500);
                    return;
                case Step.size:
                    return ok ? f.send_file() : f.finish(500);
                case Step.probe:
                    if (!ok)
                        return f.finish(404);
                    f.reply.owner.send_redirect(f.reply);
                    return f.wind_down();
                case Step.list:
                    return ok ? f.send_listing() : f.finish(404);
                case Step.entry:
                    return ok && !request.at_end ? f.stat_entry() : f.close_listing();
                case Step.stat:
                    if (ok && f.attr.writeTime != SysTime())
                        f.text.append(`,"mtime":`, f.attr.writeTime.unixTimeNs / 1_000_000_000);
                    f.text ~= '}';
                    f.wake();
                    return f.next_entry();
                case Step.check:
                    if (!ok)
                        return f.finish(404);
                    if (delete_file(f.arm(Step.erase), f.path[]) != Result.success)
                        return f.finish(500);
                    return;
                case Step.erase:
                    if (!ok)
                    {
                        writeWarning("fileserver: delete '", f.path[], "' failed: ", request.result.system_code);
                        return f.finish(500);
                    }
                    writeInfo("fileserver: deleted '", f.path[], "'");
                    return f.finish(200);
                case Step.close:
                    assert(false);
            }
        }

        void open_failed()
        {
            if (index)
                return next_index();
            if (open(arm(Step.probe), dir, path[]) != Result.success)
                finish(404);
        }

        void send_file()
        {
            HTTPMessage response = create_response(reply.ver, 200, mime_type(path[]), null);
            reply.owner.add_cors(response, reply.origin[]);
            if (reply.head)
            {
                respond(reply.stream, response, null, file.remaining);
                return wind_down();
            }
            if (!respond(reply.stream, response, &file.produce, file.remaining, &ended))
                finish(503);
        }

        void send_listing()
        {
            HTTPMessage response = create_response(reply.ver, 200, StringLit!"application/vnd.openwatt.dir+json; charset=utf-8", null);
            reply.owner.add_cors(response, reply.origin[]);
            if (reply.head)
            {
                respond(reply.stream, response, null, unknown_length);
                return wind_down();
            }
            if (path.length && path[$-1] != '/')
                path ~= '/';
            base = path.length;
            text ~= `{"entries":[`;
            next_entry();
            if (!respond(reply.stream, response, &produce_listing, unknown_length, &ended))
                finish(503);
        }

        Page* produce_listing(ref const TxRequest req, out TxStatus status)
        {
            size_t avail = text.length - sent;
            if (avail == 0)
            {
                if (closed)
                {
                    status = TxStatus.end;
                    return null;
                }
                idle = true;
                status = TxStatus.idle;
                next_entry();
                return null;
            }
            size_t n = avail < req.bytes ? avail : req.bytes;
            Page* page = alloc_tx_page(req, n, status);
            if (!page)
                return null;
            (cast(char[])page.data)[] = text[sent .. sent + n];
            sent += n;
            if (sent == text.length)
            {
                text.clear();
                sent = 0;
            }
            status = closed && text.empty ? TxStatus.end : TxStatus.more;
            next_entry();
            return page;
        }

        void next_entry()
        {
            if (done || closed || file.busy || text.length - sent >= listing_batch)
                return;
            if (read(arm(Step.entry), dir, entry) != Result.success)
                close_listing();
        }

        void stat_entry()
        {
            text.append(listed ? `,{"name":"` : `{"name":"`);
            listed = true;
            append_json_escaped(text, entry.name);
            text.append(`","dir":`, entry.is_directory ? "true" : "false");
            if (!entry.is_directory)
                text.append(`,"size":`, entry.size);
            path.resize(base);
            path ~= entry.name;
            attr = FileAttributes();
            if (get_file_attributes(arm(Step.stat), path[], attr) == Result.success)
                return;
            text ~= '}';
            wake();
            next_entry();
        }

        void close_listing()
        {
            text ~= "]}";
            closed = true;
            wake();
        }

        void wake()
        {
            if (!idle || !reply.stream)
                return;
            idle = false;
            respond_more(reply.stream);
        }

        void woken()
        {
            if (done)
                wind_down();
            else if (reply.stream)
                respond_more(reply.stream);
        }

        void ended(bool)
        {
            wind_down();
        }

        void finish(ushort code)
        {
            reply.send(code);
            wind_down();
        }

        void wind_down()
        {
            done = true;
            if (file.busy)
                return;
            file.release();
            if (file.file.is_open)
                close(arm(Step.close), file.file);
            else if (dir.is_open)
                close(arm(Step.close), dir);
            if (file.busy)
                return;
            reply.detach();
            free(&this);
        }
    }

    // PUT writes a temporary and swaps it into place, so a write that fails partway, or a connection that dies
    // mid-body, leaves the existing file untouched; a refused request still drains its body and answers at its end
    static struct Upload
    {
    nothrow @nogc:
        @disable this(this);

        this(FileServer owner, Stream stream, ref const HTTPMessage request)
        {
            reply = Reply(owner, stream, request);
            reply.lost = &pump;
        }

        int on_chunk(ref const HTTPMessage request, const(ubyte)[] chunk, bool final_chunk, ref Stream s)
        {
            if (final_chunk)
            {
                complete = true;
                if (error)
                    reply.send(error);
                else
                    respond_later(s);
            }
            else if (!error && chunk.length)
            {
                TxWriter writer = TxWriter(queue, chunk.length);
                if (writer)
                    writer.put(chunk);
                else
                    fail(500);
            }
            pump();
            return 0;
        }

        Reply reply;
        ushort error;

    private:
        enum Step : ubyte { stat, open, write, commit, rename, discard, erase }

        File file;
        FileRequest request;
        FileAttributes attr;
        Array!char target;
        Array!char tmp;
        Page* queue;
        Step step;
        bool complete;
        bool replaced;

        void begin(ref Array!char path)
        {
            target = path.move;
            tmp.append(target[], ".tmp");
            reply.claim = target[];
            if (get_file_attributes(arm(Step.stat), target[], attr) != Result.success)
                open_tmp();
        }

        ref FileRequest arm(Step next) return
        {
            step = next;
            request.callback = &advance;
            request.user_data = &this;
            return request;
        }

        void open_tmp()
        {
            Result submitted = open(arm(Step.open), file, tmp[], FileOpenMode.WriteTruncate);
            if (submitted == Result.success)
                return;
            writeWarning("fileserver: open '", tmp[], "' for write refused: ", submitted);
            fail(500);
        }

        static void advance(ref FileRequest request)
        {
            auto u = cast(Upload*)request.user_data;
            final switch (u.step)
            {
                case Step.stat:
                    u.replaced = request.result.succeeded;
                    u.open_tmp();
                    break;
                case Step.open:
                    if (request.result)
                        break;
                    writeWarning("fileserver: open '", u.tmp[], "' for write failed: ", request.result.system_code);
                    u.fail(500);
                    break;
                case Step.write:
                    if (request.result && request.bytes)
                    {
                        u.queue.offset += cast(ushort)request.bytes;
                        u.queue.length -= cast(ushort)request.bytes;
                        if (!u.queue.length)
                        {
                            Page* next = u.queue.next;
                            page_free(u.queue);
                            u.queue = next;
                        }
                        break;
                    }
                    writeWarning("fileserver: write '", u.tmp[], "' failed: ", request.result.system_code);
                    u.fail(500);
                    break;
                case Step.commit:
                    if (!request.result)
                    {
                        writeWarning("fileserver: close '", u.tmp[], "' failed: ", request.result.system_code);
                        u.fail(500);
                        delete_file(u.arm(Step.erase), u.tmp[]);
                    }
                    else if (rename_file(u.arm(Step.rename), u.tmp[], u.target[]) != Result.success)
                        u.stored(InternalResult.unsupported);
                    break;
                case Step.rename:
                    u.stored(request.result);
                    break;
                case Step.discard:
                    delete_file(u.arm(Step.erase), u.tmp[]);
                    break;
                case Step.erase:
                    break;
            }
            u.pump();
        }

        void pump()
        {
            if (request.pending())
                return;
            if (error)
            {
                free_tx_chain(queue);
                queue = null;
            }
            if (file.is_open)
            {
                if (error || (!complete && !reply.stream))
                    close(arm(Step.discard), file);
                else if (queue)
                {
                    if (write(arm(Step.write), file, queue.data) != Result.success)
                    {
                        fail(500);
                        pump();
                    }
                }
                else if (complete)
                    close(arm(Step.commit), file);
                return;
            }
            if (!complete && reply.stream)
                return;
            reply.detach();
            free(&this);
        }

        void fail(ushort code)
        {
            if (error)
                return;
            error = code;
            if (complete)
                reply.send(code);
        }

        void stored(Result result)
        {
            if (!result)
            {
                writeWarning("fileserver: could not swap '", tmp[], "' into place: ", result.system_code);
                reply.send(result == InternalResult.already_exists ? 409 : result == InternalResult.unsupported ? 501 : 500);
                delete_file(arm(Step.erase), tmp[]);
                return;
            }
            writeInfo("fileserver: stored '", target[], "'");
            reply.send(replaced ? 200 : 201);
        }
    }

    version (WebDAV)
    {
        // PROPFIND, MKCOL, COPY, MOVE and a WebDAV DELETE run as a sequence of file requests, whose end answers and frees
        static struct DavJob
        {
        nothrow @nogc:
            @disable this(this);

            this(FileServer owner, Stream stream, ref const HTTPMessage request, ref Array!char path)
            {
                reply = Reply(owner, stream, request);
                method = request.method;
                this.path = path.move;
            }

            void start()
            {
                io.callback = &advance;
                io.user_data = &this;
                switch (method)
                {
                    case HTTPMethod.PROPFIND:
                        // a collection is whatever opens as a directory: a flat store's stat cannot tell
                        return submit(Phase.propfind_open, open(io, directory, propfind_path));
                    case HTTPMethod.MKCOL:
                        return submit(Phase.mkcol_stat, get_file_attributes(io, path[], attr));
                    case HTTPMethod.COPY:
                    case HTTPMethod.MOVE:
                        return probe(path[], Phase.source_probed);
                    default:
                        return probe(path[], Phase.target_probed);
                }
            }

            Reply reply;
            Array!char path;
            Array!char dest;
            Array!char xml;
            HTTPMethod method;
            ushort status = 500;
            bool list_children;
            bool keep_existing;
            bool mount_root;
            bool want_index;

        private:
            enum max_tree_depth = 16;

            enum Phase : ubyte
            {
                propfind_open, propfind_stat, propfind_read, propfind_child, propfind_close,
                mkcol_stat, mkcol_create, mkcol_parent,
                probe_open, probe_close, probe_stat,
                source_probed, destination_probed, destination_cleared, transferred,
                target_probed, removed,
                remove_file, remove_open, remove_read, remove_entry, remove_close, remove_directory, unwind,
                copy_create, copy_open, copy_read, copy_entry, copy_close,
                file_open_source, file_open_destination, file_read, file_write, file_close_destination, file_close_written, file_discard, file_close_source,
            }

            struct Frame
            {
                Directory directory;
                Array!char source;
                Array!char destination;
            }

            FileRequest io;
            Directory directory;
            File from;
            File to;
            DirEntry entry;
            FileAttributes attr;
            Array!char href;
            Array!char child;
            Array!char child_destination;
            Result carried;
            size_t href_base;
            size_t chunk;
            Phase phase;
            Phase after;
            Phase file_after;
            ubyte depth;
            bool is_dir;
            bool have_attr;
            bool source_is_dir;
            bool replaced;
            Frame[max_tree_depth] frames;
            ubyte[512] buffer = void;

            const(char)[] propfind_path()
                => path.length ? path[] : ".";

            ref Frame top()
                => frames[depth - 1];

            static void advance(ref FileRequest request)
            {
                auto j = cast(DavJob*)request.user_data;
                j.run(request.result);
            }

            void submit(Phase next, Result submitted)
            {
                phase = next;
                if (submitted != Result.success)
                    run(submitted);
            }

            void resume(Phase next, Result result)
            {
                phase = next;
                run(result);
            }

            void probe(const(char)[] target, Phase then)
            {
                after = then;
                is_dir = have_attr = false;
                child.clear();
                child ~= target;
                submit(Phase.probe_open, open(io, directory, child[]));
            }

            void run(Result result)
            {
                final switch (phase)
                {
                    case Phase.propfind_open:
                        is_dir = !!result;
                        return submit(Phase.propfind_stat, get_file_attributes(io, propfind_path, attr));
                    case Phase.propfind_stat:
                        have_attr = !!result;
                        if (!is_dir && !have_attr)
                        {
                            status = 404;
                            return finish();
                        }
                        xml ~= `<?xml version="1.0" encoding="utf-8"?><D:multistatus xmlns:D="DAV:">`;
                        href ~= reply.target[];
                        if (is_dir && (href.empty || href[href.length - 1] != '/'))
                            href ~= '/';
                        append_response(xml, href[], is_dir, is_dir ? 0 : attr.size, have_attr ? &attr.writeTime : null, is_dir ? String() : mime_type(path[]));
                        href_base = href.length;
                        if (!is_dir)
                            return resume(Phase.propfind_close, Result.success);
                        if (!list_children)
                            return submit(Phase.propfind_close, close(io, directory));
                        return submit(Phase.propfind_read, read(io, directory, entry));
                    case Phase.propfind_read:
                        if (!result || io.at_end)
                            return submit(Phase.propfind_close, close(io, directory));
                        href.resize(href_base);
                        append_href_segment(href, entry.name);
                        if (entry.is_directory)
                            href ~= '/';
                        child.clear();
                        if (path.length)
                            child.append(path[], path[$-1] == '/' ? "" : "/");
                        child ~= entry.name;
                        return submit(Phase.propfind_child, get_file_attributes(io, child[], attr));
                    case Phase.propfind_child:
                        append_response(xml, href[], entry.is_directory, entry.size, result ? &attr.writeTime : null, entry.is_directory ? String() : mime_type(entry.name));
                        return submit(Phase.propfind_read, read(io, directory, entry));
                    case Phase.propfind_close:
                        xml ~= "</D:multistatus>";
                        status = 207;
                        return finish();

                    case Phase.mkcol_stat:
                        if (result)
                        {
                            status = 405;
                            return finish();
                        }
                        return submit(Phase.mkcol_create, create_directory(io, path[]));
                    case Phase.mkcol_create:
                        if (result)
                        {
                            writeInfo("fileserver: created collection '", path[], "'");
                            status = 201;
                            return finish();
                        }
                        carried = result;
                        // a missing intermediate collection is a 409 by spec
                        foreach_reverse (i, c; path[])
                        {
                            if (c != '/')
                                continue;
                            if (i)
                                return probe(path[0 .. i], Phase.mkcol_parent);
                            break;
                        }
                        is_dir = true;
                        goto case Phase.mkcol_parent;
                    case Phase.mkcol_parent:
                        if (!is_dir)
                            status = 409;
                        else
                            writeWarning("fileserver: mkcol '", path[], "' failed: ", carried.system_code);
                        return finish();

                    case Phase.probe_open:
                        if (!result)
                            return submit(Phase.probe_stat, get_file_attributes(io, child[], attr));
                        is_dir = true;
                        return submit(Phase.probe_close, close(io, directory));
                    case Phase.probe_close:
                        return resume(after, Result.success);
                    case Phase.probe_stat:
                        have_attr = !!result;
                        return resume(after, Result.success);

                    case Phase.source_probed:
                        if (!is_dir && !have_attr)
                        {
                            status = 404;
                            return finish();
                        }
                        // onto itself, or into its own subtree (which would recurse forever)
                        if (dest[] == path[] || (dest.length > path.length && dest[0 .. path.length] == path[] && dest[path.length] == '/'))
                        {
                            status = 403;
                            return finish();
                        }
                        source_is_dir = is_dir;
                        return probe(dest[], Phase.destination_probed);
                    case Phase.destination_probed:
                        replaced = is_dir || have_attr;
                        if (!replaced)
                            return resume(Phase.destination_cleared, Result.success);
                        if (keep_existing)
                        {
                            status = 412;
                            return finish();
                        }
                        return remove(dest[], is_dir, Phase.destination_cleared);
                    case Phase.destination_cleared:
                        if (!result)
                        {
                            writeWarning("fileserver: could not replace '", dest[], "': ", result.system_code);
                            return finish();
                        }
                        if (method == HTTPMethod.MOVE)
                            return submit(Phase.transferred, rename_file(io, path[], dest[]));
                        child.clear();
                        child ~= path[];
                        child_destination.clear();
                        child_destination ~= dest[];
                        after = Phase.transferred;
                        depth = 0;
                        if (source_is_dir)
                            return submit(Phase.copy_create, create_directory(io, child_destination[]));
                        return copy_file(Phase.transferred);
                    case Phase.transferred:
                    {
                        bool is_move = method == HTTPMethod.MOVE;
                        if (!result)
                        {
                            writeWarning("fileserver: ", is_move ? "move" : "copy", " '", path[], "' -> '", dest[], "' failed: ", result.system_code);
                            return finish();
                        }
                        writeInfo("fileserver: ", is_move ? "moved" : "copied", " '", path[], "' -> '", dest[], "'");
                        status = replaced ? 204 : 201;
                        return finish();
                    }

                    case Phase.target_probed:
                        if (is_dir && mount_root)
                            status = 403;
                        else if (!is_dir && want_index)
                            status = 405;
                        else if (!is_dir && !have_attr)
                            status = 404;
                        else
                            return remove(path[], is_dir, Phase.removed);
                        return finish();
                    case Phase.removed:
                        if (!result)
                        {
                            writeWarning("fileserver: delete '", path[], "' failed: ", result.system_code);
                            return finish();
                        }
                        writeInfo("fileserver: deleted '", path[], "'");
                        status = is_dir ? 204 : 200;
                        return finish();

                    case Phase.remove_file:
                        return resume(after, result);
                    case Phase.remove_open:
                        if (!result)
                        {
                            --depth;
                            return submit(Phase.remove_entry, delete_file(io, frames[depth].source[]));
                        }
                        return submit(Phase.remove_read, read(io, top.directory, entry));
                    case Phase.remove_read:
                        if (!result || io.at_end)
                            return submit(Phase.remove_close, close(io, top.directory));
                        child.clear();
                        child.append(top.source[], '/', entry.name);
                        if (!entry.is_directory)
                            return submit(Phase.remove_entry, delete_file(io, child[]));
                        if (depth == max_tree_depth)
                            return unwind(InternalResult.failed);
                        frames[depth].source.clear();
                        frames[depth].source ~= child[];
                        ++depth;
                        return submit(Phase.remove_open, open(io, top.directory, top.source[]));
                    case Phase.remove_entry:
                        if (!depth)
                            return resume(after, result);
                        if (!result)
                            return unwind(result);
                        return submit(Phase.remove_read, read(io, top.directory, entry));
                    case Phase.remove_close:
                        return submit(Phase.remove_directory, .remove_directory(io, top.source[]));
                    case Phase.remove_directory:
                        --depth;
                        return resume(Phase.remove_entry, result);
                    case Phase.unwind:
                        if (--depth)
                            return submit(Phase.unwind, close(io, top.directory));
                        return resume(after, carried);

                    case Phase.copy_create:
                        if (!result)
                            return depth ? unwind(result) : resume(after, result);
                        frames[depth].source.clear();
                        frames[depth].source ~= child[];
                        frames[depth].destination.clear();
                        frames[depth].destination ~= child_destination[];
                        ++depth;
                        return submit(Phase.copy_open, open(io, top.directory, top.source[]));
                    case Phase.copy_open:
                        if (!result)
                        {
                            --depth;
                            return depth ? unwind(result) : resume(after, result);
                        }
                        return submit(Phase.copy_read, read(io, top.directory, entry));
                    case Phase.copy_read:
                        if (!result || io.at_end)
                            return submit(Phase.copy_close, close(io, top.directory));
                        child.clear();
                        child.append(top.source[], '/', entry.name);
                        child_destination.clear();
                        child_destination.append(top.destination[], '/', entry.name);
                        if (!entry.is_directory)
                            return copy_file(Phase.copy_entry);
                        if (depth == max_tree_depth)
                            return unwind(InternalResult.failed);
                        return submit(Phase.copy_create, create_directory(io, child_destination[]));
                    case Phase.copy_entry:
                        if (!result)
                            return unwind(result);
                        return submit(Phase.copy_read, read(io, top.directory, entry));
                    case Phase.copy_close:
                        if (--depth)
                            return submit(Phase.copy_read, read(io, top.directory, entry));
                        return resume(after, Result.success);

                    case Phase.file_open_source:
                        if (!result)
                            return resume(file_after, result);
                        return submit(Phase.file_open_destination, open(io, to, child_destination[], FileOpenMode.WriteTruncate, FileOpenFlags.Sequential));
                    case Phase.file_open_destination:
                        carried = result;
                        if (!result)
                            return submit(Phase.file_close_source, close(io, from));
                        return submit(Phase.file_read, read(io, from, buffer[]));
                    case Phase.file_read:
                        carried = result;
                        chunk = result ? io.bytes : 0;
                        if (!chunk)
                            return submit(Phase.file_close_destination, close(io, to));
                        return submit(Phase.file_write, write(io, to, buffer[0 .. chunk]));
                    case Phase.file_write:
                        carried = result;
                        if (carried && io.bytes != chunk)
                            carried = InternalResult.failed;
                        if (!carried)
                            return submit(Phase.file_close_destination, close(io, to));
                        return submit(Phase.file_read, read(io, from, buffer[]));
                    case Phase.file_close_destination:
                        if (carried)
                            carried = result;
                        return submit(Phase.file_close_written, close(io, from));
                    case Phase.file_close_written:
                        if (!carried)
                            return submit(Phase.file_discard, delete_file(io, child_destination[]));
                        return resume(file_after, carried);
                    case Phase.file_discard:
                    case Phase.file_close_source:
                        return resume(file_after, carried);
                }
            }

            void remove(const(char)[] target, bool directory_target, Phase then)
            {
                after = then;
                depth = 0;
                if (!directory_target)
                    return submit(Phase.remove_file, delete_file(io, target));
                frames[0].source.clear();
                frames[0].source ~= target;
                depth = 1;
                submit(Phase.remove_open, open(io, top.directory, top.source[]));
            }

            void copy_file(Phase then)
            {
                file_after = then;
                submit(Phase.file_open_source, open(io, from, child[], FileOpenMode.ReadExisting, FileOpenFlags.Sequential));
            }

            void unwind(Result result)
            {
                carried = result;
                submit(Phase.unwind, close(io, top.directory));
            }

            void finish()
            {
                if (reply.live && status == 207)
                {
                    HTTPMessage response = create_response(reply.ver, 207, StringLit!"application/xml; charset=utf-8", xml[]);
                    reply.owner.add_cors(response, reply.origin[]);
                    respond(reply.stream, response);
                }
                else
                    reply.send(status);
                reply.detach();
                free(&this);
            }
        }
    }

    ObjectRef!HTTPServer _server;
    String _uri;
    String _root;
    String _allowed_origin;
    bool _registered;
    bool _auth_required;
    FileServerAccess _access;
    version (WebDAV)
        uint _lock_seq;
    Array!(Reply*) _replies;

    void remove_handlers(HTTPServer server)
    {
        server.remove_uri_handler(HTTPMethodSet.any, &handle_request);
        server.remove_uri_handler(HTTPMethodSet.any, &begin_upload);
    }

    void server_state_change(ActiveObject, StateSignal signal)
    {
        // a destroy/recreate of the server gives us a fresh (empty) handler set; re-register
        if (signal == StateSignal.offline)
            restart();
    }

    // true when the target is the mount itself, which write methods must never touch
    bool is_mount_root(ref const HTTPMessage request) const pure
        => request.request_target.length <= _uri.length + 1;

    bool authorised(ref const HTTPMessage request)
    {
        if (!_auth_required)
            return true;
        if (!request.username)
            return false;

        bool ok;
        g_app.validate_login(request.username[], request.password[], "http",
                             (AuthResult result, const(char)[]) { ok = result == AuthResult.accepted; });
        return ok;
    }

    int handle_request(ref const HTTPMessage request, ref Stream stream, const(ubyte)[] leftover)
    {
        // preflights are excluded: they never carry credentials
        if (request.method == HTTPMethod.OPTIONS)
            return handle_options(request, stream);

        Reply reply = Reply(this, stream, request);
        if (!authorised(request))
            return send_status(reply, 401);

        Array!char fs_path;
        bool want_index;
        ushort status = map_target(request.request_target[], fs_path, want_index);
        if (status != 0)
            return send_status(reply, status);

        version (WebDAV)
        {
            switch (request.method)
            {
                case HTTPMethod.PROPFIND:
                case HTTPMethod.MKCOL:
                case HTTPMethod.COPY:
                case HTTPMethod.MOVE:
                    return begin_dav(request, stream, reply, fs_path, want_index);
                case HTTPMethod.LOCK:
                    return handle_lock(reply);
                case HTTPMethod.UNLOCK:
                    return send_status(reply, 204);
                case HTTPMethod.DELETE:
                    if (_access == FileServerAccess.webdav)
                        return begin_dav(request, stream, reply, fs_path, want_index);
                    break;
                default:
                    break;
            }
        }

        if (request.method == HTTPMethod.DELETE && want_index)
            return send_status(reply, 405);

        Fetch* f = alloc!Fetch(this, stream, request, fs_path);
        if (!f)
            return -1;
        respond_later(stream);
        f.reply.attach();
        if (request.method == HTTPMethod.DELETE)
            f.remove();
        else if (!want_index)
            f.open_file();
        // a JSON directory request is a listing even where an index exists; this
        // is how the web file browser enumerates, at every access level
        else if (request.header("Accept")[].contains("application/json"))
            f.list();
        else
            f.next_index();
        return 0;
    }

    // PUT and DELETE are not CORS-safelisted, so a browser always preflights them
    int handle_options(ref const HTTPMessage request, ref Stream stream)
    {
        HTTPMessage response = create_response(request.http_version, 204, String(), null);

        String allow = StringLit!"GET, HEAD, OPTIONS";
        if (_access >= FileServerAccess.write)
            allow = StringLit!"GET, HEAD, PUT, DELETE, OPTIONS";
        version (WebDAV)
        {
            if (_access == FileServerAccess.webdav)
            {
                allow = StringLit!"GET, HEAD, PUT, DELETE, OPTIONS, PROPFIND, MKCOL, COPY, MOVE, LOCK, UNLOCK";
                response.headers ~= HTTPParam(StringLit!"DAV", StringLit!"1, 2");
                response.headers ~= HTTPParam(StringLit!"MS-Author-Via", StringLit!"DAV");
            }
        }
        response.headers ~= HTTPParam(StringLit!"Allow", allow);

        if (add_cors(response, request.header("Origin")[]))
        {
            response.headers ~= HTTPParam(StringLit!"Access-Control-Allow-Methods", allow);
            response.headers ~= HTTPParam(StringLit!"Access-Control-Allow-Headers", StringLit!"Authorization, Content-Type, Depth, Destination, Overwrite");
            response.headers ~= HTTPParam(StringLit!"Access-Control-Max-Age", StringLit!"86400");
        }
        respond(stream, response);
        return 0;
    }

    // resolves a request target to a filesystem path beneath root; returns 0 and fills fs_path,
    // or the HTTP status the request should be refused with
    ushort map_target(const(char)[] target, ref Array!char fs_path, out bool want_index)
    {
        // the server dispatches on a path-boundary longest-prefix match, so `rel` is
        // always empty or starts with '/'.
        const(char)[] rel = target[_uri.length .. $];

        want_index = rel.length == 0 || rel[$-1] == '/';
        while (rel.length && rel[0] == '/')
            rel = rel[1 .. $];

        char[1024] decode_buf = void;
        if (url_decode_length(rel) > decode_buf.length)
            return 414;
        ptrdiff_t decoded_len = url_decode(rel, decode_buf[]);
        if (decoded_len < 0)
            return 400;
        const(char)[] decoded = decode_buf[0 .. decoded_len];

        fs_path ~= _root[];
        if (fs_path.length && fs_path[$-1] != '/' && fs_path[$-1] != '\\')
            fs_path ~= '/';

        const(char)[] p = decoded;
        while (p.length)
        {
            const(char)[] seg = p.split!'/';
            if (seg.length == 0 || seg == ".")
                continue;
            if (seg == "..")
                return 403; // refuse to escape the root
            foreach (c; seg)
            {
                if (c == '\\' || c == '\0')
                    return 400;
            }
            fs_path ~= seg;
            if (p.length)
                fs_path ~= '/';
        }
        return 0;
    }

    // PUT is registered apart from the other methods: it streams its body to disk as it arrives, so an upload is
    // never subject to the server's max_buffered_body
    StreamingChunkHandler begin_upload(ref const HTTPMessage request, ref Stream stream)
    {
        Array!char fs_path;
        bool want_index;
        ushort status = authorised(request) ? 0 : 401;
        if (status == 0)
            status = map_target(request.request_target[], fs_path, want_index);
        if (status == 0 && want_index)
            status = 405; // a directory names no file to write

        if (status == 0)
        {
            foreach (r; _replies)
            {
                if (r.claim == fs_path[])
                {
                    status = 409; // concurrent upload to the same target would share the temporary
                    break;
                }
            }
        }

        Upload* u = alloc!Upload(this, stream, request);
        if (!u)
            return null;
        u.reply.attach();
        u.error = status;
        if (status == 0)
            u.begin(fs_path);

        if (request.http_version >= HTTPVersion.V1_1 && request.header("Expect")[] == "100-continue")
            stream.send_bytes("HTTP/1.1 100 Continue\r\n\r\n");

        return &u.on_chunk;
    }

    version (WebDAV)
    {
        int begin_dav(ref const HTTPMessage request, ref Stream stream, ref Reply reply, ref Array!char fs_path, bool want_index)
        {
            bool list_children;
            Array!char dest_path;
            switch (request.method)
            {
                case HTTPMethod.PROPFIND:
                    // an absent Depth means infinity per RFC 4918, and infinity is refused like
                    // most servers do: clients walk Depth 1 instead
                    String depth = request.header("Depth");
                    if (depth.empty || depth[] == "infinity")
                        return send_status(reply, 403);
                    list_children = depth[] != "0";
                    break;
                case HTTPMethod.MKCOL:
                    if (request.content.length)
                        return send_status(reply, 415); // request body formats are not supported
                    if (is_mount_root(request))
                        return send_status(reply, 405);
                    break;
                case HTTPMethod.COPY:
                case HTTPMethod.MOVE:
                    const(char)[] dest = destination_path(request.header("Destination")[]);
                    if (dest.length == 0 || dest[0] != '/')
                        return send_status(reply, 400);
                    // a destination beyond this mount is a gateway role we refuse
                    if (dest.length < _uri.length || dest[0 .. _uri.length] != _uri[] || (dest.length > _uri.length && dest[_uri.length] != '/'))
                        return send_status(reply, 502);
                    bool dest_index;
                    ushort status = map_target(dest, dest_path, dest_index);
                    if (status != 0)
                        return send_status(reply, status);
                    if (is_mount_root(request) || dest.length <= _uri.length + 1)
                        return send_status(reply, 403);
                    break;
                default:
                    break;
            }

            DavJob* j = alloc!DavJob(this, stream, request, fs_path);
            if (!j)
                return -1;
            j.dest = dest_path.move;
            j.list_children = list_children;
            j.keep_existing = request.header("Overwrite")[] == "F";
            j.mount_root = is_mount_root(request);
            j.want_index = want_index;
            respond_later(stream);
            j.reply.attach();
            j.start();
            return 0;
        }

        // locks are granted but never enforced: single-user embedded storage has no
        // contention worth arbitrating, but Windows and macOS clients refuse to mount
        // read-write without a lock grant to hold
        int handle_lock(ref Reply reply)
        {
            Array!char token;
            token.append("opaquelocktoken:openwatt-", ++_lock_seq);

            Array!char xml;
            xml ~= `<?xml version="1.0" encoding="utf-8"?><D:prop xmlns:D="DAV:"><D:lockdiscovery><D:activelock>` ~
                   "<D:locktype><D:write/></D:locktype><D:lockscope><D:exclusive/></D:lockscope>" ~
                   "<D:depth>infinity</D:depth><D:timeout>Second-3600</D:timeout><D:locktoken><D:href>";
            xml ~= token[];
            xml ~= "</D:href></D:locktoken></D:activelock></D:lockdiscovery></D:prop>";

            HTTPMessage response = create_response(reply.ver, 200, StringLit!"application/xml; charset=utf-8", xml[]);
            response.headers ~= HTTPParam(StringLit!"Lock-Token", tconcat("<", token[], ">").make_string());
            add_cors(response, reply.origin[]);
            respond(reply.stream, response);
            return 0;
        }
    }

    bool add_cors(ref HTTPMessage response, const(char)[] origin)
    {
        HTTPServer server = _server.get;
        enum mask = ulong(1) << prop_index!(typeof(this), "allowed-origin");
        String* policy = (_props_set & mask) ? &_allowed_origin : null;
        return server ? server.add_cors(response, origin, policy) : false;
    }

    int send_status(ref Reply reply, ushort code)
    {
        HTTPMessage response = reply.head
            ? create_response(reply.ver, code, String(), null)
            : create_response(reply.ver, code, StringLit!"text/plain; charset=utf-8", status_text(code)[]);
        if (code == 401)
            response.headers ~= HTTPParam(StringLit!"WWW-Authenticate", StringLit!`Basic realm="OpenWatt", charset="UTF-8"`);
        add_cors(response, reply.origin[]);
        respond(reply.stream, response);
        return 0;
    }

    // a directory named without its trailing slash redirects to it, so a
    // path that names a directory is always distinguishable from a file
    void send_redirect(ref Reply reply)
    {
        HTTPMessage response = create_response(reply.ver, 301, String(), null);
        response.flags = HTTPFlags.ForceBody; // a 301 without Content-Length reads as body-until-close
        response.headers ~= HTTPParam(StringLit!"Location", tconcat(reply.target[], "/").make_string());
        add_cors(response, reply.origin[]);
        respond(reply.stream, response);
    }
}


String mime_type(const(char)[] path) pure
{
    size_t name_start = 0;
    foreach_reverse (i, c; path)
    {
        if (c == '/' || c == '\\')
        {
            name_start = i + 1;
            break;
        }
    }
    const(char)[] name = path[name_start .. $];

    size_t dot = name.length;
    foreach_reverse (i, c; name)
    {
        if (c == '.')
        {
            dot = i;
            break;
        }
    }
    if (dot == name.length)
        return StringLit!"application/octet-stream";

    const(char)[] ext = name[dot + 1 .. $];
    char[16] lower_buf = void;
    if (ext.length > lower_buf.length)
        return StringLit!"application/octet-stream";
    foreach (i, c; ext)
        lower_buf[i] = (c >= 'A' && c <= 'Z') ? cast(char)(c + 32) : c;

    switch (lower_buf[0 .. ext.length])
    {
        case "html":
        case "htm":     return StringLit!"text/html; charset=utf-8";
        case "css":     return StringLit!"text/css; charset=utf-8";
        case "js":
        case "mjs":     return StringLit!"text/javascript; charset=utf-8";
        case "json":    return StringLit!"application/json; charset=utf-8";
        case "map":     return StringLit!"application/json";
        case "xml":     return StringLit!"application/xml; charset=utf-8";
        case "txt":
        case "conf":
        case "log":     return StringLit!"text/plain; charset=utf-8";
        case "yaml":
        case "yml":     return StringLit!"text/yaml; charset=utf-8";
        case "csv":     return StringLit!"text/csv; charset=utf-8";
        case "md":      return StringLit!"text/markdown; charset=utf-8";
        case "svg":     return StringLit!"image/svg+xml";
        case "png":     return StringLit!"image/png";
        case "jpg":
        case "jpeg":    return StringLit!"image/jpeg";
        case "gif":     return StringLit!"image/gif";
        case "ico":     return StringLit!"image/x-icon";
        case "webp":    return StringLit!"image/webp";
        case "bmp":     return StringLit!"image/bmp";
        case "woff":    return StringLit!"font/woff";
        case "woff2":   return StringLit!"font/woff2";
        case "ttf":     return StringLit!"font/ttf";
        case "otf":     return StringLit!"font/otf";
        case "eot":     return StringLit!"application/vnd.ms-fontobject";
        case "wasm":    return StringLit!"application/wasm";
        case "pdf":     return StringLit!"application/pdf";
        default:        return StringLit!"application/octet-stream";
    }
}


private void append_json_escaped(ref Array!char json, const(char)[] s)
{
    import urt.string.ascii : hex_digits;

    foreach (c; s)
    {
        if (c == '"' || c == '\\')
        {
            json ~= '\\';
            json ~= c;
        }
        else if (c < 0x20)
        {
            json ~= `\u00`;
            json ~= hex_digits[c >> 4];
            json ~= hex_digits[c & 0xF];
        }
        else
            json ~= c;
    }
}


version (WebDAV):
private:

void append_response(ref Array!char xml, const(char)[] href, bool is_dir, ulong size, const(SysTime)* mtime, String mime)
{
    xml ~= "<D:response><D:href>";
    xml ~= href;
    xml ~= "</D:href><D:propstat><D:prop><D:resourcetype>";
    if (is_dir)
        xml ~= "<D:collection/>";
    xml ~= "</D:resourcetype>";
    if (!is_dir)
    {
        xml.append("<D:getcontentlength>", size, "</D:getcontentlength>");
        if (!mime.empty)
            xml.append("<D:getcontenttype>", mime[], "</D:getcontenttype>");
    }
    if (mtime)
    {
        xml ~= "<D:getlastmodified>";
        http_date((*mtime).getDateTime(), xml);
        xml ~= "</D:getlastmodified>";
    }
    xml ~= "</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>";
}

// percent-encodes one path segment into an href; the strict is_url set also
// escapes XML metacharacters, so hrefs need no separate XML escaping
void append_href_segment(ref Array!char href, const(char)[] name)
{
    import urt.string.ascii : is_url, hex_digits;

    foreach (c; name)
    {
        if (c.is_url)
            href ~= c;
        else
        {
            href ~= '%';
            href ~= hex_digits[c >> 4];
            href ~= hex_digits[c & 0xF];
        }
    }
}

// absolute-URI destinations are stripped to their path
const(char)[] destination_path(const(char)[] dest) pure
{
    if (dest.length <= 3)
        return dest;
    foreach (i; 0 .. dest.length - 2)
    {
        if (dest[i] != ':' || dest[i + 1] != '/' || dest[i + 2] != '/')
            continue;
        dest = dest[i + 3 .. $];
        foreach (j, c; dest)
        {
            if (c == '/')
                return dest[j .. $];
        }
        return null;
    }
    return dest;
}


version (fs_host) unittest
{
    import urt.file : create_directory, remove_directory;
    import driver.fs.host : host_backend;

    assert(create_directory("fileserver_test.tmp"));
    assert(mount_filesystem("up", host_backend("fileserver_test.tmp")));

    HTTPMessage request;
    Stream none;
    FileServer.Upload* u = alloc!(FileServer.Upload)(null, null, request);
    Array!char path;
    path ~= "up/f";
    static immutable ubyte[64] data = 7;
    u.complete = true;
    u.begin(path);
    u.on_chunk(request, data[], false, none);
    process_file_completions(() => u.step == FileServer.Upload.Step.write);
    assert(u.request.pending && u.queue);
    u.fail(500);
    process_file_completions(() => !FileSystemModule.busy());

    assert(unmount_filesystem("up"));
    assert(remove_directory("fileserver_test.tmp"));
}
