# Loading libchdb. The library is opened at the first query rather than at
# `using LibChDB`, so loading the package is fast, and works where there is no
# engine build.

# The entry points of chDB's C ABI (chdb.h in chdb-core) this package calls.
struct Engine
    handle::Ptr{Cvoid}
    connect::Ptr{Cvoid}
    close_conn::Ptr{Cvoid}
    query_n::Ptr{Cvoid}
    result_buffer::Ptr{Cvoid}
    result_length::Ptr{Cvoid}
    result_error::Ptr{Cvoid}
    destroy_query_result::Ptr{Cvoid}
    # C_NULL on engines that predate them.
    result_column_count::Ptr{Cvoid}
    result_column_name::Ptr{Cvoid}
    result_column_type::Ptr{Cvoid}
    version::Ptr{Cvoid}
    shutdown::Ptr{Cvoid}
    # Host Columns (26.11.2-rc.5): tables from Julia's memory, results as column views.
    register_table::Ptr{Cvoid}
    unregister_table::Ptr{Cvoid}
    query_columns_n::Ptr{Cvoid}
    result_chunk_count::Ptr{Cvoid}
    result_column::Ptr{Cvoid}
    column_layout::Ptr{Cvoid}
    column_type::Ptr{Cvoid}
    column_row_count::Ptr{Cvoid}
    column_value_width::Ptr{Cvoid}
    column_values::Ptr{Cvoid}
    column_offsets::Ptr{Cvoid}
    column_null_map::Ptr{Cvoid}
    column_child_count::Ptr{Cvoid}
    column_child::Ptr{Cvoid}
    column_child_name::Ptr{Cvoid}
end

const ENGINE = Ref{Union{Engine, Nothing}}(nothing)
const ENGINE_LOCK = ReentrantLock()

"""
    LibChDB.libchdb_path()

The engine library LibChDB loads: the one the environment variable `CHDB_LIB_PATH`
names (the file, or a directory with `libchdb.so`, on Windows `libchdb.dll`, in it),
else the `libchdb` artifact for this platform, which Pkg downloads when it installs
the package.
"""
function libchdb_path()
    path = get(ENV, "CHDB_LIB_PATH", "")
    if isempty(path)
        return artifact_library(HostPlatform())
    end
    file = isdir(path) ? joinpath(path, LIBRARY) : path
    isfile(file) || throw(ArgumentError("CHDB_LIB_PATH is set to $path, which is not a $LIBRARY or a directory with one"))
    return abspath(file)
end

# chdb-core's name for the library: macOS has a libchdb.so too.
const LIBRARY = Sys.iswindows() ? "libchdb.dll" : "libchdb.so"
const ARTIFACTS_TOML = joinpath(dirname(@__DIR__), "Artifacts.toml")

# `artifact"libchdb"` would look the artifact up when the package is compiled,
# and fail there on a platform without an engine build. With the platform as a
# variable, the lookup happens here, so the package loads everywhere and the
# first query says why it cannot run.
function artifact_library(platform)
    if artifact_meta("libchdb", ARTIFACTS_TOML; platform) === nothing
        name = sprint(show, MIME"text/plain"(), Platform(arch(platform), os(platform); libc = libc(platform)))
        throw(ChDBError("chDB has no engine build for $name, only for Linux (glibc) and macOS on x86_64 and aarch64, and Windows on x86_64. To use an engine built for this platform, set CHDB_LIB_PATH"))
    end
    return joinpath(@artifact_str("libchdb", platform), LIBRARY)
end

function engine()
    e = ENGINE[]
    e === nothing || return e
    return lock(ENGINE_LOCK) do
        something(ENGINE[], load_engine(libchdb_path()))
    end
end

function load_engine(path)
    handle = Libdl.dlopen(path, Libdl.RTLD_NOW | Libdl.RTLD_LOCAL)
    required(name) = Libdl.dlsym(handle, name)
    optional(name) = something(Libdl.dlsym(handle, name; throw_error = false), C_NULL)
    e = Engine(
        handle,
        required(:chdb_connect),
        required(:chdb_close_conn),
        required(:chdb_query_n),
        required(:chdb_result_buffer),
        required(:chdb_result_length),
        required(:chdb_result_error),
        required(:chdb_destroy_query_result),
        optional(:chdb_result_column_count),
        optional(:chdb_result_column_name),
        optional(:chdb_result_column_type),
        optional(:chdb_version),
        optional(:chdb_shutdown),
        optional(:chdb_register_table),
        optional(:chdb_unregister_table),
        optional(:chdb_query_columns_n),
        optional(:chdb_result_chunk_count),
        optional(:chdb_result_column),
        optional(:chdb_column_layout),
        optional(:chdb_column_type),
        optional(:chdb_column_row_count),
        optional(:chdb_column_value_width),
        optional(:chdb_column_values),
        optional(:chdb_column_offsets),
        optional(:chdb_column_null_map),
        optional(:chdb_column_child_count),
        optional(:chdb_column_child),
        optional(:chdb_column_child_name),
    )
    # Julia uses SIGSEGV for GC safepoints and handles SIGINT itself: keep chDB
    # from installing its own handlers over them.
    set_signal_handlers = optional(:chdb_set_signal_handlers_enabled)
    set_signal_handlers == C_NULL || ccall(set_signal_handlers, Cvoid, (Cint,), 0)
    ENGINE[] = e
    # Close every connection and stop the engine's threads before Julia exits,
    # so that none of them runs while the process tears down.
    atexit(shutdown)
    return e
end

# Data frames go to and from the engine through its Host Columns entry points.
function require_host_columns(e::Engine)
    fields = (:result_column_count, :result_column_name, :result_column_type, :register_table, :unregister_table,
        :query_columns_n, :result_chunk_count, :result_column, :column_layout, :column_type, :column_row_count,
        :column_value_width, :column_values, :column_offsets, :column_null_map, :column_child_count, :column_child,
        :column_child_name)
    all(f -> getfield(e, f) != C_NULL, fields) ||
        throw(ChDBError("this chDB engine cannot exchange tables; it is older than 26.11.2-rc.5"))
    return
end

"""
    LibChDB.version()

The version of the chDB engine, loading it first if needed.
"""
function version()
    e = engine()
    e.version == C_NULL && return missing
    return unsafe_string(ccall(e.version, Cstring, ()))
end

# Open connections, with the temporary directory each one owns, so that they
# can all be closed when Julia exits.
const OPEN_CONNECTIONS = Dict{Ptr{Cvoid}, Union{String, Nothing}}()
# Temporary directories of sessions the garbage collector closed. A finalizer
# leaves file system work to the next Session, close or the exit hook. On Windows
# also directories that could not be deleted yet.
const ORPHANED_DIRECTORIES = String[]
const OPEN_LOCK = Threads.SpinLock()
# Set by the exit hook: the engine is stopped for the rest of the process.
const STOPPED = Ref(false)

function shutdown()
    e = ENGINE[]
    e === nothing && return
    open = lock(OPEN_LOCK) do
        STOPPED[] = true
        collect(pairs(OPEN_CONNECTIONS))
    end
    for (conn, temporary) in open
        close_connection(conn) && temporary !== nothing && remove_directory(temporary)
    end
    remove_orphaned_directories()
    e.shutdown == C_NULL || ccall(e.shutdown, Cint, ())
    # What Windows did not delete while the engine was running.
    remove_orphaned_directories()
    return
end

# A Session's connection is also closed when the exit hook closes them all, so
# whether it is open is decided here rather than by the Session.
is_open_connection(conn::Ptr{Cvoid}) = conn != C_NULL && lock(() -> haskey(OPEN_CONNECTIONS, conn), OPEN_LOCK)

function remove_orphaned_directories()
    directories = lock(OPEN_LOCK) do
        found = copy(ORPHANED_DIRECTORIES)
        empty!(ORPHANED_DIRECTORIES)
        found
    end
    foreach(remove_directory, directories)
    return
end

# Windows does not delete a file that is open, in a virus scanner for one. The
# directory is then tried again by the next Session, close or the exit hook.
function remove_directory(dir)
    try
        rm(dir; recursive = true, force = true)
    catch e
        Sys.iswindows() && e isa Base.IOError || rethrow()
        lock(() -> push!(ORPHANED_DIRECTORIES, dir), OPEN_LOCK)
    end
    return
end

# Closes a connection unless it was closed already; true if this call closed it.
function close_connection(conn::Ptr{Cvoid})
    owned = lock(OPEN_LOCK) do
        haskey(OPEN_CONNECTIONS, conn) || return false
        delete!(OPEN_CONNECTIONS, conn)
        return true
    end
    owned && ccall(engine().close_conn, Cvoid, (Ptr{Cvoid},), conn)
    return owned
end
