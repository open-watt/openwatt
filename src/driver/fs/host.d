module driver.fs.host;

version (fs):
version (Embedded) {} else:

import urt.file;
import urt.mem : alloc, free;
import urt.mem.temp : tconcat;
import urt.result : InternalResult, Result;
import urt.string : String;

import manager.fs : Command, CommandKind, FileRequest;

import driver.fs : FileBackend, FileBackendOps, FileCaps;

nothrow @nogc:


struct HostRoot
{
    String path;
}

// A null root is the working directory.
FileBackend host_backend(HostRoot* root = null)
    => FileBackend(root, &ops);


private:

version (Windows)
    enum rename_caps = FileCaps.rename;
else
    enum rename_caps = FileCaps.rename | FileCaps.atomic_replace;

immutable FileBackendOps ops = {
    execute: &execute,
    caps: cast(FileCaps)(rename_caps | FileCaps.directories),
};

void execute(void* context, ref FileRequest request)
{
    Command* c = &request.command();
    const(char)[] root = context ? (cast(HostRoot*)context).path[] : null;
    File* file = c.handle ? cast(File*)c.handle.state : null;
    size_t bytes;
    bool end;
    Result result = Result.success;
    final switch (c.kind)
    {
        case CommandKind.open:
            result = open_file(*c, host_path(root, c.path));
            break;
        case CommandKind.close:
            close(*file);
            free(file);
            break;
        case CommandKind.read:
            result = read(*file, c.buffer, bytes);
            break;
        case CommandKind.read_at:
            result = read_at(*file, c.buffer, c.offset, bytes);
            break;
        case CommandKind.write:
            result = write(*file, c.data, bytes);
            break;
        case CommandKind.write_at:
            result = write_at(*file, c.data, c.offset, bytes);
            break;
        case CommandKind.get_size:
            *c.value = get_size(*file);
            break;
        case CommandKind.set_size:
            result = set_size(*file, c.offset);
            break;
        case CommandKind.get_pos:
            *c.value = get_pos(*file);
            break;
        case CommandKind.set_pos:
            result = set_pos(*file, c.offset);
            break;
        case CommandKind.flush:
            result = flush(*file);
            break;
        case CommandKind.stat:
            result = get_file_attributes(host_path(root, c.path), *c.attributes);
            break;
        case CommandKind.rename:
            result = replace(host_path(root, c.path), host_path(root, c.destination));
            break;
        case CommandKind.remove:
            result = delete_file(host_path(root, c.path));
            break;
        case CommandKind.create_directory:
            result = create_directory(host_path(root, c.path));
            break;
        case CommandKind.remove_directory:
            result = remove_directory(host_path(root, c.path));
            break;
        case CommandKind.open_directory:
        case CommandKind.open_directory_for_create:
            result = open_directory(*c, host_path(root, c.path));
            break;
        case CommandKind.read_directory:
            end = !read(*cast(Directory*)c.handle.state, *c.entry);
            break;
        case CommandKind.close_directory:
            close_directory(cast(Directory*)c.handle.state);
            break;
        case CommandKind.format:
        case CommandKind.volume_info:
            assert(false);
    }
    request.complete(result, bytes, end);
}

const(char)[] host_path(const(char)[] root, const(char)[] path)
{
    if (!root.length)
        return path.length ? path : ".";
    return path.length ? tconcat(root, '/', path) : root;
}

Result open_file(ref Command c, const(char)[] path)
{
    File* file = alloc!File();
    if (!file)
        return InternalResult.no_memory;
    Result result = open(*file, path, c.mode, c.flags);
    if (result)
        c.handle.state = file;
    else
        free(file);
    return result;
}

Result replace(const(char)[] source, const(char)[] destination)
{
    version (Windows)
        delete_file(destination);
    return rename_file(source, destination);
}

Result open_directory(ref Command c, const(char)[] path)
{
    Directory* dir = alloc!Directory();
    if (!dir)
        return InternalResult.no_memory;
    Result result = open(*dir, path);
    if (result)
        c.handle.state = dir;
    else
        free(dir);
    return result;
}

void close_directory(Directory* dir)
{
    close(*dir);
    free(dir);
}


unittest
{
    import urt.fibre : Fibre;
    import urt.string : StringLit;

    static __gshared HostRoot root = HostRoot(StringLit!"fs_host_test.tmp");

    static void exercise(void*) nothrow @nogc
    {
        import fs = manager.fs;
        alias FileAdmission = fs.FileAdmission, FileRequest = fs.FileRequest;

        FileRequest request;
        bool run(scope FileAdmission delegate(ref FileRequest) nothrow @nogc submit)
            => fs.await_file(request, submit) == FileAdmission.accepted && request.result;

        fs.File file;
        fs.Directory dir;
        DirEntry entry;
        FileAttributes attributes;
        char[8] buffer;

        assert(fs.mount_filesystem("host", host_backend(&root)));
        assert(run((ref r) => fs.create_directory(r, "host/sub")));
        static immutable string[2] names = ["host/sub/f", "host/sub/g"];
        foreach (name; names)
        {
            assert(run((ref r) => fs.open(r, file, name, FileOpenMode.WriteTruncate)));
            assert(run((ref r) => fs.write(r, file, name[$ - 1 .. $])));
            assert(run((ref r) => fs.close(r, file)));
        }
        assert(run((ref r) => fs.rename_file(r, "host/sub/f", "host/sub/g")));
        assert(run((ref r) => fs.open(r, dir, "/host/sub/")));
        assert(run((ref r) => fs.read(r, dir, entry)) && !request.at_end && entry.name == "g" && entry.size == 1);
        assert(run((ref r) => fs.read(r, dir, entry)) && request.at_end);
        assert(run((ref r) => fs.close(r, dir)));
        assert(run((ref r) => fs.open(r, file, "host/sub/g", FileOpenMode.ReadExisting)));
        assert(run((ref r) => fs.read(r, file, buffer[])) && buffer[0 .. request.bytes] == "f");
        assert(fs.unmount_filesystem("host") == false);
        assert(run((ref r) => fs.close(r, file)));
        assert(run((ref r) => fs.get_file_attributes(r, "host/sub/g", attributes)) && attributes.size == 1);
        assert(run((ref r) => fs.delete_file(r, "host/sub/g")));
        assert(!run((ref r) => fs.get_file_attributes(r, "host/sub/g", attributes)));
        assert(run((ref r) => fs.remove_directory(r, "host/sub")));
        assert(fs.unmount_filesystem("host"));
    }

    assert(create_directory(root.path[]));
    auto fibre = Fibre(&exercise, null);
    fibre.resume();
    assert(fibre.is_finished());
    assert(remove_directory(root.path[]));
}
