module router.stream.file;

version (fs):

import urt.lifetime;
import urt.mem : alloc, free;
import urt.mem.pagepool : Page, page_free;
import urt.result : Result;
import urt.string;
import urt.time;

import manager.base;
import manager.collection;
import manager.console;
import manager.fs;
import manager.plugin;

import router.stream;

nothrow @nogc:


// reads a file into the pages a sink pulls, ending after remaining bytes or at EOF; a failed read aborts and keeps the result
// the pull goes idle while a read is in flight, and woken runs when it lands
struct FileProducer
{
nothrow @nogc:
    @disable this(this);

    enum ulong to_eof = ulong.max;

    File file;
    FileRequest request;    // the owner's to open and close with while !busy
    ulong remaining;
    Result failure;
    void delegate() nothrow @nogc woken;

    bool busy() const
        => request.pending();

    Page* produce(ref const TxRequest req, out TxStatus status)
    {
        if (request.pending())
        {
            status = TxStatus.idle;
            return null;
        }
        if (!_page)
        {
            if (_after == TxStatus.more)
                read(req, status);
            else
                status = _after;
            return null;
        }
        Page* page = take_tx_page(_page, req, status, _after);
        if (page && !_page && _after == TxStatus.more)
            read(req, status);
        return page;
    }

    // what was read and not taken is dropped
    void release()
    {
        assert(!request.pending());
        if (_page)
            page_free(_page);
        _page = null;
    }

private:
    Page* _page;
    TxStatus _after;

    void read(ref const TxRequest req, out TxStatus status)
    {
        if (remaining == 0)
        {
            status = _after = TxStatus.end;
            return;
        }
        size_t take = remaining < req.bytes ? cast(size_t)remaining : req.bytes;
        if (take > max_tx_page)
            take = max_tx_page;
        _page = alloc_tx_page(req, take, status);
        if (!_page)
            return;
        request.callback = &landed;
        request.user_data = &this;
        if (manager.fs.read(request, file, _page.data) == Result.success)
        {
            status = TxStatus.idle;
            return;
        }
        release();
        status = _after = TxStatus.abort;
    }

    static void landed(ref FileRequest request)
    {
        auto p = cast(FileProducer*)request.user_data;
        size_t got = request.bytes;
        if (!request.result || got == 0 || (got != p._page.length && p.remaining != to_eof))
        {
            p.failure = request.result;
            p._after = request.result && got == 0 && p.remaining == to_eof ? TxStatus.end : TxStatus.abort;
            p.release();
        }
        else
        {
            p._page.length = cast(ushort)got;
            if (p.remaining != to_eof && (p.remaining -= got) == 0)
                p._after = TxStatus.end;
        }
        p.woken();
    }
}


enum FileMode : ubyte
{
    truncate,  // overwrite tx file from the start
    append,    // append to existing tx file
}


final class FileStream : Stream
{
    alias Properties = AliasSeq!(Prop!("tx-file", tx_file),
                                 Prop!("rx-file", rx_file),
                                 Prop!("tx-mode", tx_mode));
nothrow @nogc:

    enum type_name = "file";
    enum path = "/stream/file";

    this(CID id, ObjectFlags flags = ObjectFlags.none)
    {
        super(collection_type_info!FileStream, id, flags, StreamOptions.none);
    }

    ~this()
    {
    }

    // Properties

    final ref const(String) tx_file() const pure => _tx_path;
    final void tx_file(String value)
    {
        if (value == _tx_path)
            return;
        _tx_path = value.move;
        mark_set!(typeof(this), "tx-file")();
        restart();
    }

    final ref const(String) rx_file() const pure => _rx_path;
    final void rx_file(String value)
    {
        if (value == _rx_path)
            return;
        _rx_path = value.move;
        mark_set!(typeof(this), "rx-file")();
        restart();
    }

    final FileMode tx_mode() const pure => _tx_mode;
    final void tx_mode(FileMode value)
    {
        if (value == _tx_mode)
            return;
        _tx_mode = value;
        mark_set!(typeof(this), "tx-mode")();
        restart();
    }

    // API

    override size_t tx_request() const
        => _tx.is_open ? super.tx_request() : 0;

protected:
    override ptrdiff_t transmit(const(void)[] data)
    {
        if (!_tx.is_open)
            return -1;
        if (_tx_request.pending())
            return 0;
        size_t n = data.length < _tx_buffer.length ? data.length : _tx_buffer.length;
        _tx_buffer[0 .. n] = data[0 .. n];
        _tx_request.callback = &written;
        _tx_request.user_data = cast(void*)this;
        return write(_tx_request, _tx, _tx_buffer[0 .. n]) == Result.success ? n : -1;
    }

    override Duration tx_retry_interval() const
        => Duration.zero;

    override bool validate() const pure
        => _tx_path.length != 0 || _rx_path.length != 0;

    override CompletionStatus startup()
    {
        if (!_opening)
        {
            _opening = true;
            FileOpenMode mode = _tx_mode == FileMode.append ? FileOpenMode.WriteAppend : FileOpenMode.WriteTruncate;
            if (!open_file(_tx_request, _tx, _tx_path[], mode) || !open_file(_rx_request, _rx, _rx_path[], FileOpenMode.ReadExisting))
                return CompletionStatus.error;
        }
        if (_tx_request.pending() || _rx_request.pending())
            return CompletionStatus.continue_;
        if ((_tx_path.length && !_tx.is_open) || (_rx_path.length && !_rx.is_open))
            return CompletionStatus.error;
        if ((_tx.is_open && !(_tx_buffer = alloc(buffer_size)).ptr) || (_rx.is_open && !(_rx_buffer = alloc(buffer_size)).ptr))
            return CompletionStatus.error;
        read_rx();
        return CompletionStatus.complete;
    }

    override CompletionStatus shutdown()
    {
        close_file(_tx_request, _tx);
        close_file(_rx_request, _rx);
        if (_tx_request.pending() || _rx_request.pending())
            return CompletionStatus.continue_;
        free(_tx_buffer);
        free(_rx_buffer);
        _tx_buffer = null;
        _rx_buffer = null;
        _opening = false;
        return CompletionStatus.complete;
    }

    override void rx_handler_changed()
    {
        if (running)
            read_rx();
    }

private:
    enum buffer_size = 1024;

    String _tx_path;
    String _rx_path;
    File _tx;
    File _rx;
    FileRequest _tx_request;
    FileRequest _rx_request;
    void[] _tx_buffer;
    void[] _rx_buffer;
    FileMode _tx_mode;
    bool _opening;

    bool open_file(ref FileRequest request, ref File file, const(char)[] path, FileOpenMode mode)
    {
        if (!path.length)
            return true;
        request.callback = null;
        return open(request, file, path, mode, FileOpenFlags.Sequential) == Result.success;
    }

    void close_file(ref FileRequest request, ref File file)
    {
        if (!file.is_open || request.pending())
            return;
        request.callback = null;
        close(request, file);
    }

    void read_rx()
    {
        if (!_incoming || !_rx.is_open || _rx_request.pending())
            return;
        _rx_request.callback = &received;
        _rx_request.user_data = cast(void*)this;
        if (read(_rx_request, _rx, _rx_buffer) != Result.success)
            close_file(_rx_request, _rx);
    }

    static void received(ref FileRequest request)
    {
        auto s = cast(FileStream)request.user_data;
        if (!s.running)
            return;
        if (!request.result || request.bytes == 0)
            return s.close_file(request, s._rx);
        s.incoming(s._rx_buffer[0 .. request.bytes], getTime());
        if (s.running)
            s.read_rx();
    }

    static void written(ref FileRequest request)
    {
        auto s = cast(FileStream)request.user_data;
        if (!s.running)
            return;
        if (!request.result || request.bytes == 0)
            return s.fail_line();
        const(void)[] rest = request.command().data[request.bytes .. $];
        if (rest.length && write(request, s._tx, rest) == Result.success)
            return;
        if (rest.length)
            return s.fail_line();
        s.drain_tx();
    }
}


struct FileStreamModule
{
    mixin DeclareStaticModule!"stream.file";
nothrow @nogc:

    static void init()
    {
        g_app.register_enum!FileMode();
        g_app.console.register_collection!FileStream();
    }
}


version (FreeStanding) {} else
unittest
{
    import urt.file : create_directory, remove_directory;
    import driver.fs.host : host_backend;

    enum root = "fileproducer_test.tmp";

    static struct Sink
    {
    nothrow @nogc:
        FileProducer producer;
        size_t total;
        TxStatus status;

        void pull()
        {
            do
            {
                Page* page = producer.produce(TxRequest(4096), status);
                if (!page)
                    continue;
                total += page.length;
                page_free(page);
            }
            while (status == TxStatus.more);
        }

        bool done() const
            => status == TxStatus.end || status == TxStatus.abort;
    }

    static Sink* drain(const(char)[] name, ulong length)
    {
        Sink* sink = alloc!Sink();
        sink.producer.remaining = length;
        sink.producer.woken = &sink.pull;
        sink.producer.request.callback = null;
        assert(open(sink.producer.request, sink.producer.file, name, FileOpenMode.ReadExisting) == Result.success);
        process_file_completions(() => !sink.producer.busy);
        assert(sink.producer.file.is_open);
        sink.pull();
        assert(sink.status == TxStatus.idle && sink.producer.busy, "the pull waits on the read");
        process_file_completions(() => sink.done);
        sink.producer.release();
        sink.producer.request.callback = null;
        assert(close(sink.producer.request, sink.producer.file) == Result.success);
        process_file_completions(() => !sink.producer.busy);
        return sink;
    }

    assert(create_directory(root));
    scope (exit) remove_directory(root);
    assert(mount_filesystem("fp", host_backend(root)));

    char[3000] text = 'x';
    FileTransfer save;
    assert(save_file(save, "fp/data", text[]) == Result.success);
    process_file_completions(() => !save.pending);
    assert(save.result);

    // a declared length bounds the read, and a file shorter than it aborts
    Sink* bounded = drain("fp/data", 2000);
    assert(bounded.total == 2000 && bounded.status == TxStatus.end);
    free(bounded);
    Sink* longer = drain("fp/data", 4000);
    assert(longer.status == TxStatus.abort);
    free(longer);

    // read to EOF whatever the file claims
    Sink* whole = drain("fp/data", FileProducer.to_eof);
    assert(whole.total == 3000 && whole.status == TxStatus.end && whole.producer.failure);
    free(whole);

    FileRequest erase;
    assert(delete_file(erase, "fp/data") == Result.success);
    process_file_completions(() => !erase.pending);
    assert(unmount_filesystem("fp"));
}
