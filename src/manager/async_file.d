module manager.async_file;

version (Windows) version = NativeFilesystem;
else version (linux) version = NativeFilesystem;
version (UseLittleFS) version = EmbeddedFilesystem;
else version (UseSpiffs) version = EmbeddedFilesystem;
else version (UseTuyaUF) version = EmbeddedFilesystem;

version (NativeFilesystem) enum reactor_files_supported = true;
else version (EmbeddedFilesystem) enum reactor_files_supported = true;
else enum reactor_files_supported = false;

version (Embedded)
{
    import manager.console.session : Session;

    void mount_filesystem(Session session, const(char)[] backend, const(char)[] path) nothrow @nogc
    {
        version (EmbeddedFilesystem)
        {
            if (backend == "auto")
            {
                version (UseLittleFS) backend = "littlefs";
                else version (UseSpiffs) backend = "spiffs";
                else version (UseTuyaUF) backend = "uf";
            }
            if (!mount_file_backend(path, backend))
                session.write_line("filesystem mount failed");
        }
        else if (backend != "auto" || path != "/")
            session.write_line("filesystem backend unavailable");
    }
}

static if (reactor_files_supported)
{
    import urt.atomic : MemoryOrder, atomicLoad, atomicStore;
    import urt.fibre : Fibre, get_fibre, is_in_fibre, yield;
    import urt.file : FileAdmission, FileCallbackContext, FileOperation, FileRequest,
        file_backends, file_mounts, mount_file_backend;
    import urt.result : InternalResult, Result;
    import urt.time : MonoTime;

    import manager : EventPriority, register_doorbell, ring, ring_from_isr;

nothrow @nogc:

    bool register_startup_files()
    {
        version (NativeFilesystem)
        {
            import urt.driver.fs.native : register_native_filesystem;
            return register_native_filesystem() && mount_file_backend("", "native");
        }
        else
        {
            version (UseLittleFS)
            {
                import urt.driver.fs.littlefs : register_littlefs_filesystem;
                if (!register_littlefs_filesystem())
                    return false;
            }
            version (UseSpiffs)
            {
                import urt.driver.fs.spiffs : register_spiffs_filesystem;
                if (!register_spiffs_filesystem())
                    return false;
            }
            version (UseTuyaUF)
            {
                import urt.driver.fs.tuya_uf : register_tuya_uf_filesystem;
                if (!register_tuya_uf_filesystem())
                    return false;
            }
            return true;
        }
    }

    bool have_startup_files()
        => file_mounts.has_root();

    void init_file_completions()
    {
        _doorbell = register_doorbell(&dispatch_completed, EventPriority.control);
        version (BareMetal)
        {
            import urt.driver.fs.preempt_worker : embedded_file_worker_wake;
            embedded_file_worker_wake(&wake_file_worker);
        }
    }

    // Keep this operation and the request's borrowed storage alive until reactor delivery.
    struct ReactorFileOperation
    {
    nothrow @nogc:

        @disable this(this);

        alias Completion = void function(void*, ref FileOperation) nothrow @nogc;

        FileAdmission submit(FileRequest request, Completion completion, void* context,
                             bool native_path = false)
        {
            if (_completion || !completion)
                return FileAdmission.invalid;
            if (_operation.is_done())
                _operation.reset();

            _completion = completion;
            _context = context;
            _operation.callback = &on_complete;
            _operation.user_data = &this;
            atomicStore!(MemoryOrder.relaxed)(_ready, false);
            _next = _pending;
            _pending = &this;

            version (NativeFilesystem)
                auto admission = native_path ? file_backends.find("native").submit(_operation, request)
                                             : file_mounts.submit(_operation, request);
            else
                auto admission = file_mounts.submit(_operation, request);
            if (admission != FileAdmission.accepted)
            {
                _pending = _next;
                _completion = null;
            }
            return admission;
        }

    private:
        FileOperation _operation;
        Completion _completion;
        void* _context;
        ReactorFileOperation* _next;
        shared bool _ready;
    }

    Result await_file(FileRequest request, out size_t bytes, bool native_path = false)
        => await_file(request, bytes, cast(bool*)null, native_path);

    Result await_file(FileRequest request, out bool end_of_directory)
    {
        size_t bytes;
        return await_file(request, bytes, &end_of_directory, false);
    }

private:
    Result await_file(FileRequest request, out size_t bytes, bool* end_of_directory, bool native_path)
    {
        static void resume_fibre(void* context, ref FileOperation)
        {
            (cast(Fibre*)context).resume();
        }

        assert(is_in_fibre());
        ReactorFileOperation pending;
        if (pending.submit(request, &resume_fibre, &get_fibre(), native_path) != FileAdmission.accepted)
            return InternalResult.failed;

        // Only the reactor resumes this fibre, even if the storage task completed during submit().
        yield();
        bytes = pending._operation.bytes_transferred();
        if (end_of_directory)
            *end_of_directory = pending._operation.end_of_directory();
        return pending._operation.result();
    }

    __gshared ubyte _doorbell;
    __gshared ReactorFileOperation* _pending;

    bool on_complete(ref FileOperation operation, FileCallbackContext context)
    {
        auto pending = cast(ReactorFileOperation*)operation.user_data;
        atomicStore!(MemoryOrder.release)(pending._ready, true);
        if (context == FileCallbackContext.interrupt)
            return ring_from_isr(_doorbell);
        ring(_doorbell);
        return false;
    }

    version (BareMetal)
    {
        void wake_file_worker()
        {
            ring(_doorbell);
        }
    }

    void dispatch_completed(MonoTime)
    {
        version (BareMetal)
        {
            import urt.driver.fs.preempt_worker : service_embedded_file_worker;
            if (service_embedded_file_worker())
                ring(_doorbell);
        }
        auto pending = _pending;
        _pending = null;
        while (pending)
        {
            auto current = pending;
            pending = current._next;
            if (!atomicLoad!(MemoryOrder.acquire)(current._ready))
            {
                current._next = _pending;
                _pending = current;
                continue;
            }

            auto completion = current._completion;
            current._completion = null;
            completion(current._context, current._operation);
        }
    }
}
