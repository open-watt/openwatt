module manager.console.command;

import manager;
import manager.collection;
import manager.console;
import manager.console.builtin_commands;
import manager.console.session;
import manager.features : has;
import manager.expression : NamedArgument, ScriptCommand, Script, Expression, EvalContext, free_script_commands, parse_commands;

import urt.array;
import urt.map;
import urt.mem;
import urt.meta.nullable;
import urt.string;
import urt.string.format : tconcat;
import urt.variant;


//version = ExcludeAutocomplete;
//version = ExcludeHelpText;


enum CommandCompletionState : ubyte
{
    in_progress,        ///< Command is still in progress
    cancel_requested,   ///< A cancel has been requested
    cancel_pending,     ///< Waiting for cancellation to complete

    // These are finishing states, command will stop
    finished,           ///< Command execution has finished
    cancelled,          ///< Command was aborted for some reason
    error,              ///< Command was aborted for some reason
    timeout,            ///< Command was aborted for some reason
}

// Behaviour shared by a family of commands; all function commands share one.
struct CommandClass
{
nothrow @nogc:
    alias ExecFn = CommandState function(ref Command cmd, Session session, Scope* _scope, const Variant[] args, const NamedArgument[] named_args, out Variant result) nothrow @nogc;
    alias SuggestFn = Array!String function(ref Command cmd, ref Console console, const(char)[] cmd_line, Scope* _scope, Scope* user_scope) nothrow @nogc;
    alias CompleteFn = MutableString!0 function(ref Command cmd, ref Console console, const(char)[] cmd_line, Scope* _scope, Scope* user_scope) nothrow @nogc;
    alias HelpFn = const(char)[] function(ref const Command cmd, const(char)[] args) nothrow @nogc;

    ExecFn exec;
    SuggestFn suggest;      // null = no suggestions
    CompleteFn complete;    // null = default completion derived from suggest

    version (ExcludeHelpText) {} else
        HelpFn help_fn;     // non-null wins over desc.help_text
}

// A command's constant identity; each registration site emits one as static immutable data.
struct CommandDesc
{
nothrow @nogc:
    immutable(CommandClass)* cls;
    String name;

    version (ExcludeHelpText) {} else
        String help_text;
}

struct FunctionArgument
{
    alias ConvertFn = const(char)[] function(ref const Variant v, void* arg) nothrow @nogc;

    enum Flags : ubyte
    {
        none     = 0,
        optional = 1 << 0,  // Nullable: absence is not an error
    }

    String name;
    ConvertFn convert;
    Array!String function(const(char)[]) nothrow @nogc suggest;
    ushort offset;          // byte offset of the parameter within the command's argument tuple
    Flags flags;
    version (ExcludeHelpText) {} else
        String type_name;   // prefixed with '?' if the param is Nullable
}

struct Command
{
nothrow @nogc:

    immutable(CommandDesc)* desc;
    void* instance;

    bool opCast(T : bool)() const pure
        => desc !is null;

    const(char)[] name() const pure
        => desc.name[];

    CommandState execute(Session session, Scope* _scope, const Variant[] args, const NamedArgument[] named_args, out Variant result)
        => desc.cls.exec(this, session, _scope, args, named_args, result);

    MutableString!0 complete(ref Console console, const(char)[] cmd_line, Scope* _scope, Scope* user_scope = null)
    {
        version (ExcludeAutocomplete)
            return null;
        else
        {
            if (desc.cls.complete)
                return desc.cls.complete(this, console, cmd_line, _scope, user_scope);

            MutableString!0 result = cmd_line;
            Array!String tokens = suggest(console, cmd_line, _scope, user_scope);
            if (tokens.empty)
                return result;
            size_t last_token = cmd_line.length;
            while (last_token > 0 && !is_separator(cmd_line[last_token - 1]))
                --last_token;
            result ~= get_completion_suffix(cmd_line[last_token .. cmd_line.length], tokens);
            return result;
        }
    }

    Array!String suggest(ref Console console, const(char)[] cmd_line, Scope* _scope, Scope* user_scope = null)
    {
        version (ExcludeAutocomplete)
            return Array!String();
        else
            return desc.cls.suggest ? desc.cls.suggest(this, console, cmd_line, _scope, user_scope) : Array!String();
    }

    version (ExcludeHelpText) {} else
    const(char)[] help(const(char)[] args) const
        => desc.cls.help_fn ? desc.cls.help_fn(this, args)
         : desc.help_text ? desc.help_text[]
         : "No help available for this command.";
}

extern(C++)
class CommandState
{
extern(D):
nothrow @nogc:

    Session session;
    Command* command;
    Variant result;

    this(Session session, Command* command = null)
    {
        this.session = session;
        this.command = command;
    }

    // declared, not implied by `result`, so the extern(C++) destructor is virtual
    ~this() {}

    CommandCompletionState update()
    {
        return CommandCompletionState.finished;
    }

    abstract void request_cancel();

    bool consumes_input() const pure
        => false;

    void receive_input(const(char)[]) {}
}


final class Context : CommandState
{
nothrow @nogc:

    ~this()
    {
        free_script_commands(owned_script);
    }

    enum FrameKind : ubyte
    {
        block,          // :if/:while body, sub-eval [...] sub-context's siblings: propagates :return
        function_,      // :run, top-level, [...] substitution: absorbs :return into its result
    }

    Array!char source;                          // owned text buffer that owned_script[] borrows from (top-level only)
    Array!ScriptCommand owned_script;           // owned parsed commands (top-level only)
    Script held_script;                     // refcount holder for child contexts created from a Script value
    const(ScriptCommand)[] script;              // iterated view (owned_script[], held_script.commands, or borrowed from parent)
    Scope* root_scope;                          // root for /-prefixed commands
    Scope* script_scope;                        // root for :-prefixed scripting verbs
    Map!(String, Variant) owned_locals;         // backing for top-level locals
    Map!(String, Variant)* locals;              // active locals; points at own, session, or parent's
    FrameKind frame_kind = FrameKind.block;     // determines whether :return propagates or absorbs here

    enum State : ubyte
    {
        next_stmt,
        resolving_subs,
        awaiting_sub,
        dispatching,
        awaiting_result,
        done,
    }

    this(Session session, Scope* root_scope, Scope* script_scope, Array!char source, Array!ScriptCommand script)
    {
        super(session, null);
        this.root_scope = root_scope;
        this.script_scope = script_scope;
        this.source = source.move;
        this.owned_script = script.move;
        this.script = this.owned_script[];
        this.locals = (session !is null) ? &session._session_locals : &this.owned_locals;
        this.frame_kind = FrameKind.function_;
    }

    this(Session session, Scope* root_scope, Scope* script_scope, const(ScriptCommand)[] script, Map!(String, Variant)* locals, FrameKind frame_kind)
    {
        super(session, null);
        this.root_scope = root_scope;
        this.script_scope = script_scope;
        this.script = script;
        this.locals = locals;
        this.frame_kind = frame_kind;
    }

    this(Session session, Scope* root_scope, Scope* script_scope, ref const Script body_, Map!(String, Variant)* locals, FrameKind frame_kind)
    {
        super(session, null);
        this.root_scope = root_scope;
        this.script_scope = script_scope;
        this.held_script = body_;
        this.script = this.held_script.commands;
        this.locals = locals;
        this.frame_kind = frame_kind;
    }

    override CommandCompletionState update()
    {
        while (true)
        {
            if (session !is null && session._returning)
            {
                assert(_waiting_on is null, "in-flight child should have settled _returning before returning");
                if (frame_kind == FrameKind.function_)
                {
                    result = session._return_value.move;
                    session._returning = false;
                }
                _state = State.done;
                return CommandCompletionState.finished;
            }

            final switch (_state)
            {
                case State.next_stmt:
                    if (_stmt >= script.length)
                    {
                        _state = State.done;
                        return CommandCompletionState.finished;
                    }
                    _pending_subs.clear();
                    _sub_results.clear();
                    _sub_index = 0;
                    collect_pending_subs(script[_stmt]);
                    _state = _pending_subs.length > 0 ? State.resolving_subs : State.dispatching;
                    break;

                case State.resolving_subs:
                    if (_sub_index >= _pending_subs.length)
                    {
                        _state = State.dispatching;
                        break;
                    }
                    const(Expression)* node = _pending_subs[_sub_index];
                    _waiting_on = alloc!Context(session, root_scope, script_scope, node.cmd_list(), locals, FrameKind.function_);
                    _state = State.awaiting_sub;
                    goto case State.awaiting_sub;

                case State.awaiting_sub:
                    CommandCompletionState cs = _waiting_on.update();
                    if (cs < CommandCompletionState.finished)
                        return cs;
                    _sub_results[_pending_subs[_sub_index]] = _waiting_on.result.move;
                    free(_waiting_on);
                    _waiting_on = null;
                    ++_sub_index;
                    _state = State.resolving_subs;
                    break;

                case State.dispatching:
                    if (dispatch_current())
                    {
                        ++_stmt;
                        _state = State.next_stmt;
                        break;
                    }
                    _state = State.awaiting_result;
                    goto case State.awaiting_result;

                case State.awaiting_result:
                    CommandCompletionState cs = _waiting_on.update();
                    if (cs < CommandCompletionState.finished)
                        return cs;
                    result = _waiting_on.result.move;
                    free(_waiting_on);
                    _waiting_on = null;
                    ++_stmt;
                    _state = State.next_stmt;
                    break;

                case State.done:
                    return CommandCompletionState.finished;
            }
        }
        assert(false);
    }

    override void request_cancel()
    {
        if (_waiting_on)
            _waiting_on.request_cancel();
    }

    override bool consumes_input() const pure
        => _waiting_on !is null && _waiting_on.consumes_input();

    override void receive_input(const(char)[] data)
    {
        if (_waiting_on)
            _waiting_on.receive_input(data);
    }

private:
    State _state = State.next_stmt;
    size_t _stmt = 0;
    CommandState _waiting_on;

    Array!(const(Expression)*) _pending_subs;
    Map!(const(Expression)*, Variant) _sub_results;
    size_t _sub_index = 0;

    bool dispatch_current()
    {
        const(ScriptCommand)* cmd = &script[_stmt];

        Scope* node;
        if (cmd.command.front_is('/'))
            node = root_scope;
        else if (cmd.command.front_is(':'))
            node = script_scope;
        else
            node = session._cur_scope;

        EvalContext ctx;
        ctx.locals = locals;
        ctx.sub_results = &_sub_results;

        Array!Variant vars;
        Array!NamedArgument named_vars;
        vars ~= Variant(cmd.command);
        foreach (ref arg; cmd.args)
            vars ~= arg.evaluate(ctx);
        foreach (ref arg; cmd.named_args)
            named_vars ~= NamedArgument(arg.name.get_str(), arg.value.evaluate(ctx));

        Variant stmt_result;
        Context saved = session._executing_context;
        session._executing_context = this;
        scope(exit) session._executing_context = saved;

        // walk path segments. descend() checks sub-scopes; on miss we fall back
        // to find_command at the current node to catch leaves. Run out of
        // segments on a pure namespace = cd into it.
        const(Variant)[] args = vars[];
        Command* leaf = null;
        while (args.length > 0)
        {
            if (!args[0].isString)
                assert(false, "path segment must be an identifier");
            const(char)[] seg = args[0].asString;

            Scope* next = node.descend(*session._console, seg);
            if (next is null)
            {
                const(char)[] core = seg;
                if (core.front_is('/') || core.front_is(':'))
                    core = core[1..$];

                if (core != "..")
                {
                    if (Command* found = node.find_command(*session._console, core))
                    {
                        leaf = found;
                        args = args[1..$];
                        break;
                    }
                    session.write_output(tconcat("Error: no command `", core, "`"), true);
                }
                else
                    session.write_output("Error: '..' used at top level", true);
                result = stmt_result.move;
                return true;
            }

            args = args[1..$];
            if (next is node)
                continue;       // lone '/' or ':' — stayed put
            node = next;
        }

        if (leaf is null)
        {
            session.set_scope(node);
            result = stmt_result.move;
            return true;
        }

        _waiting_on = leaf.execute(session, node, args, named_vars[], stmt_result);
        if (_waiting_on is null)
        {
            result = stmt_result.move;
            return true;
        }
        return false;
    }

    void collect_pending_subs(ref const ScriptCommand cmd)
    {
        foreach (ref arg; cmd.args)
            arg.gather_command_evals(_pending_subs);
        foreach (ref arg; cmd.named_args)
            arg.value.gather_command_evals(_pending_subs);
    }
}

nothrow @nogc:

inout(char)[] take_identifier(ref inout(char)[] s) pure
{
    if (s.length == 0)
        return s[0..0];
    if (!is_alpha(s[0]) && s[0] != '-' && s[0] != '_')
        return s[0..0];
    size_t i = 1;
    for (; i < s.length; ++i)
    {
        if (!is_alpha_numeric(s[i]) && s[i] != '-' && s[i] != '_')
            break;
    }
    inout(char)[] r = s[0 .. i];
    s = s[i .. $];
    return r;
}

bool front_is(const(char)[] s, char c) pure
{
    return s.length > 0 && s[0] == c;
}

bool front_is(const(char)[] s, const(char)[] s2) pure
{
    return s.length >= s2.length && s[0..s2.length] == s2[];
}


version (unittest):

// Run a script string against a fresh StringSession; returns the captured output and the script's result Variant.
// Output includes both `:put` writes and the auto-echo of the final result Variant (matching the prompt loop).
private void run_script(ref Console console, const(char)[] script_text, out MutableString!0 output, out Variant result)
{
    auto s = console.createSession!StringSession();
    scope(exit)
    {
        console.destroy_session(s);
        Collection!Session().update_all();
    }

    // Drive the command to completion, in case it's latent.
    CommandState cmd = console.execute(s, script_text, result);
    bool finished()
    {
        if (cmd is null || cmd.update() < CommandCompletionState.finished)
            return cmd is null;
        result = cmd.result.move;
        free(cmd);
        cmd = null;
        return true;
    }
    static if (has!"fs")
    {
        import manager.fs : process_file_completions;
        process_file_completions(&finished);
    }
    else
    {
        for (int i = 0; i < 1024 && !finished(); ++i)
        {
        }
    }
    assert(cmd is null, "command did not finish");

    // Mirror the prompt loop's auto-echo of a non-null result Variant.
    if (!result.isNull)
    {
        ptrdiff_t l = result.toString(null, null, null);
        if (l > 0)
        {
            Array!char buffer;
            l = result.toString(buffer.extend(l), null, null);
            s.write_line(buffer[0..l]);
        }
    }

    output = s.takeOutput();
}

unittest
{
    import urt.mem : alloc, free;

    static class Parent : CommandState
    {
    nothrow @nogc:
        uint* destroyed;

        this(uint* destroyed)
        {
            super(null);
            this.destroyed = destroyed;
        }

        ~this() { *destroyed |= 1; }
        override void request_cancel() {}
    }

    static final class Child : Parent
    {
    nothrow @nogc:
        this(uint* destroyed) { super(destroyed); }
        ~this() { *destroyed |= 2; }
    }

    uint destroyed;
    CommandState state = alloc!Child(&destroyed);
    free(state);
    assert(destroyed == 3, "free through CommandState runs the derived and parent destructors");
}

unittest
{

    // Bare Console — no Application — exercises only the script primitives
    // (:set, :put, :if, :while, :run, :return, :eval, :help). Avoids
    // pulling in module pre_init that touches platform NPCap on Windows.
    // Heap-allocated and leaked: Console registers itself in a __gshared list
    // and never removes itself, so the address must outlive the test.
    Console* console = alloc!Console(null, StringLit!"test.command");

    MutableString!0 out_;
    Variant r;

    // :set writes locals; $var reads them in the same script.
    run_script(*console, ":set x=42; :set y=$x; :put $y", out_, r);
    assert(out_[] == "42\n");

    // :if takes the then-branch when cond is truthy, else-branch otherwise.
    run_script(*console, ":if cond=1 then={ :put yes } else={ :put no }", out_, r);
    assert(out_[] == "yes\n");
    run_script(*console, ":if cond=0 then={ :put yes } else={ :put no }", out_, r);
    assert(out_[] == "no\n");

    // :run executes a script value, sharing the parent's locals.
    run_script(*console, ":set x=99; :set s={ :put $x }; :run script=$s", out_, r);
    assert(out_[] == "99\n");

    // :while loops until cond returns false; each iteration sees current locals.
    run_script(*console, ":set i=0; :while cond={ :eval ($i < 3) } do={ :put $i; :set i=($i + 1) }", out_, r);
    assert(out_[] == "0\n1\n2\n");

    // The script's last statement's result is returned via the out-param AND auto-echoed.
    run_script(*console, ":set x=10; :eval ($x * 2)", out_, r);
    assert(r.asLong == 20);
    assert(out_[] == "20\n");

    // :put produces no result Variant, so no auto-echo line follows the put output.
    run_script(*console, ":put hello", out_, r);
    assert(r.isNull);
    assert(out_[] == "hello\n");

    // text quoted for a saved script reads back as one value, whatever it holds
    {
        import manager.base : append_config_value;
        MutableString!0 saved;
        saved.append(":put ");
        Variant hostile = Variant("a\"; :put $x\n:put b \\");
        append_config_value(saved, hostile);
        run_script(*console, saved[], out_, r);
        assert(out_[] == "a\"; :put $x\n:put b \\\n");
    }

    // :return unwinds the enclosing function frame, setting its result.
    run_script(*console, ":return 42", out_, r);
    assert(r.asLong == 42);
    assert(out_[] == "42\n");

    // :return propagates through :if (block frame) up to the enclosing top-level (function frame).
    run_script(*console, ":if cond=1 then={ :return 7 }; :put unreached", out_, r);
    assert(r.asLong == 7);
    assert(out_[] == "7\n");

    // :return breaks :while early without spinning the loop further.
    run_script(*console, ":set i=0; :while cond={ :eval 1 } do={ :put $i; :return done }", out_, r);
    assert(out_[] == "0\ndone\n");

    // :return inside [...] is absorbed by the substitution (function frame), value flows out.
    run_script(*console, ":put [ :return 9 ]", out_, r);
    assert(out_[] == "9\n");

    // Session locals persist across separate Console.execute calls on the same session.
    auto s = console.createSession!StringSession();
    scope(exit)
    {
        console.destroy_session(s);
        Collection!Session().update_all();
    }
    console.execute(s, ":set x=42", r);
    console.execute(s, ":put $x", r);
    assert(s.getOutput() == "42\n");

    version (Tiny) {} else
    {
        import urt.mem.reclaim : memory_in_use;
        console.execute(s, ":put a b", r);
        s.takeOutput();
        size_t in_use = memory_in_use();
        console.execute(s, ":put a b", r);
        s.takeOutput();
        assert(memory_in_use() == in_use, "an executed script frees the commands it parsed");
    }

    static if (has!"fs")
    {
        import urt.file : create_directory, remove_directory;
        import fs = manager.fs;
        import driver.fs.host : host_backend;

        enum root = "command_test.tmp";
        assert(create_directory(root));
        scope(exit) remove_directory(root);

        import manager.system : fs_mount;
        console.register_command!(fs_mount, "mount")("/system/fs", cast(void*)null);
        run_script(*console, "/system/fs/mount fs=host mountpoint=files/", out_, r);
        assert(out_[].contains("specify exactly one"));
        run_script(*console, "/system/fs/mount fs=host mountpoint=files/ path=" ~ root ~ " region=storage", out_, r);
        assert(out_[].contains("specify exactly one"));
        run_script(*console, "/system/fs/mount fs=host mountpoint=files/ path=" ~ root, out_, r);
        assert(out_[].contains("mounted host") && fs.mounted("files/test"));
        assert(fs.unmount_filesystem("files/"));

        assert(fs.mount_filesystem("", host_backend(root)));
        scope(exit) fs.unmount_filesystem("");

        enum filename = "command_run_file.tmp";
        fs.FileTransfer save;
        assert(fs.run_file_transfer(save, (ref t) => fs.save_file(t, filename, ":put from-file")));

        run_script(*console, ":run file=" ~ filename, out_, r);
        assert(out_[] == "from-file\n");
        run_script(*console, ":run file=command_run_file.missing", out_, r);
        assert(out_[].contains("cannot read"));

        fs.FileRequest remove;
        assert(fs.run_file_request(remove, (ref r) => fs.delete_file(r, filename)));
    }

    // :help <name> prints meaningful text for known commands; unknown names produce an error.
    version (ExcludeHelpText) {} else
    {
        run_script(*console, ":help return", out_, r);
        assert(out_[].contains("Stop running"), "help return should mention stopping");

        run_script(*console, ":help bogus", out_, r);
        assert(out_[].contains("Unknown command"));
    }
}
