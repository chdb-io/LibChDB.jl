using Base.BinaryPlatforms: Platform
using CategoricalArrays
using LibChDB
using DataFrames
using Dates
using DBInterface
using PooledArrays
using Sockets
using Tables
using Test
using UUIDs

@testset "LibChDB" begin
    @testset "engine" begin
        @test LibChDB.version() isa String
        @test occursin(r"^\d+\.\d+", LibChDB.version())
        if !haskey(ENV, "CHDB_LIB_PATH")
            # The engine comes from the libchdb artifact.
            @test occursin("artifacts", LibChDB.libchdb_path())
        end
        withenv("CHDB_LIB_PATH" => tempname()) do
            @test_throws ArgumentError LibChDB.libchdb_path()
        end
        # A platform without an engine build fails at the first query, not at `using LibChDB`.
        @test_throws "no engine build for Windows i686," LibChDB.artifact_library(Platform("i686", "windows"))
        @test_throws "no engine build for Linux x86_64 {libc=musl}" LibChDB.artifact_library(Platform("x86_64", "linux"; libc = "musl"))
    end

    @testset "query" begin
        @test query("SELECT 1") == "1\n"
        @test query("SELECT 1 AS x"; format = "CSVWithNames") == "\"x\"\n1\n"
        @test query("SELECT 'a' AS s, 2 AS n"; format = "JSONEachRow") == "{\"s\":\"a\",\"n\":2}\n"
        @test query("SELECT number FROM numbers(3)"; format = "TSV") == "0\n1\n2\n"
        @test query("SELECT 1 WHERE 0") == ""
        @test query("SELECT 'café 中文'"; format = "TSV") == "café 中文\n"
        @test query("SELECT 1; SELECT 2") == "1\n2\n"
        # A binary format's bytes, NULs included.
        parquet = query("SELECT number FROM numbers(10)"; format = "Parquet")
        @test codeunits(parquet)[1:4] == codeunits("PAR1")
        @test query("SELECT 'a\\0b'"; format = "TSVRaw") == "a\0b\n"
        # A file by its path, with forward slashes on Windows too: a backslash is an escape in SQL.
        path = replace(joinpath(mktempdir(), "数据 é.csv"), '\\' => '/')
        write(path, "1,a\n2,b\n")
        @test query("SELECT sum(c1), max(c2) FROM file('$path')") == "3,\"b\"\n"
    end

    @testset "tasks" begin
        # Tasks run on stacks of their own, which chDB's stack check used to reject.
        @test fetch(@async query("SELECT 1")) == "1\n"
        @test fetch(Threads.@spawn begin
            s = Session()
            try
                query(s, "SELECT 2")
            finally
                close(s)
            end
        end) == "2\n"
        @test fetch(@async try query("SELEC 1") catch e; e end) isa ChDBError
        # A thread's first query may run in a task, and later ones in the root task. In a
        # process of its own, since the root task has run queries in this one.
        code = """
            using LibChDB
            print(fetch(@async query("SELECT 1")))
            print(query("SELECT 2"))
            print(fetch(@async query("SELECT 3")))
            """
        out = read(`$(Base.julia_cmd()) --startup-file=no --project=$(Base.active_project()) -e $code`, String)
        @test out == "1\n2\n3\n"
    end

    @testset "errors" begin
        e = try
            query("SELEC 1")
        catch e
            e
        end
        @test e isa ChDBError
        @test occursin("Syntax error", e.msg)
        @test occursin("ChDBError", sprint(showerror, e))
        @test_throws ChDBError query("SELECT * FROM no_such_table_chdb_jl")
        @test_throws ChDBError query("SELECT 1"; format = "NoSuchFormat")
        # The session keeps working after an error.
        @test query("SELECT 2") == "2\n"
    end

    @testset "tables" begin
        session = LibChDB.default_session()
        r = DBInterface.execute(session, """
            SELECT toInt32(-3) AS i, toInt64(-5) AS i64, toUInt64(18446744073709551615) AS u64, 2.5 AS f, true AS b,
                   'café' AS s, toLowCardinality('lc') AS lc, toDecimal64(12.345, 3) AS dec, CAST(NULL AS Nullable(Int32)) AS n,
                   toDate('2024-03-01') AS d, toDate32('1900-01-01') AS d32""")
        @test Tables.istable(r)
        @test occursin("1 rows × 11 columns", sprint(show, r))
        df = DataFrame(r)
        @test names(df) == ["i", "i64", "u64", "f", "b", "s", "lc", "dec", "n", "d", "d32"]
        @test df.i == Int32[-3]
        @test df.i64 == [-5]
        @test df.u64 == [typemax(UInt64)]
        @test df.f == [2.5]
        @test df.b == [true]
        @test df.s == ["café"]
        @test df.lc == ["lc"]
        @test df.dec ≈ [12.345]
        @test isequal(df.n, [missing])
        @test eltype(df.n) == Union{Missing, Int32}
        @test df.d == [Date(2024, 3, 1)]
        @test df.d32 == [Date(1900, 1, 1)]

        # Types that need the ClickHouse type to read.
        df = DataFrame(DBInterface.execute(session, """
            SELECT toDateTime('2024-01-02 03:04:05', 'Asia/Shanghai') AS dt,
                   toDateTime64('2024-01-02 03:04:05.123', 3, 'UTC') AS dt64,
                   toDateTime64('2024-01-02 03:04:05.123456789', 9) AS dt64ns,
                   CAST(NULL AS Nullable(DateTime('UTC'))) AS ndt,
                   CAST('b' AS Enum8('a' = 1, 'b' = -2, 'it''s' = 5)) AS e,
                   'xy'::FixedString(3) AS fs, toUUID('6d38d288-5b13-4714-b6e4-faa59ffd49d8') AS u,
                   toIPv4('1.2.3.4') AS ip4, toIPv6('2001:db8::1') AS ip6,
                   toInt128(-5) AS i128, toUInt128(5) AS u128, toInt256(-7) AS i256""" ))
        @test df.dt == [DateTime(2024, 1, 1, 19, 4, 5)]  # UTC
        @test df.dt64 == [DateTime(2024, 1, 2, 3, 4, 5, 123)]
        @test df.dt64ns == [DateTime(2024, 1, 2, 3, 4, 5, 123)]
        @test isequal(df.ndt, [missing]) && eltype(df.ndt) == Union{Missing, DateTime}
        @test df.e == ["b"]
        @test df.fs == ["xy"]
        @test df.u == [UUID("6d38d288-5b13-4714-b6e4-faa59ffd49d8")]
        @test df.ip4 == [ip"1.2.3.4"]
        @test df.ip6 == [ip"2001:db8::1"]
        @test df.i128 == Int128[-5] && df.u128 == UInt128[5] && df.i256 == [BigInt(-7)]

        df = DataFrame(DBInterface.execute(session, "SELECT [1, 2, 3] AS a, tuple(1, 'x') AS t, map('k', 7) AS m, [toDate('2024-01-01')] AS dates"))
        @test collect(df.a[1]) == [1, 2, 3]
        @test df.t[1][2] == "x"
        @test df.m[1] == Dict("k" => 7)
        @test collect(df.dates[1]) == [Date(2024, 1, 1)]

        # Many chunks, and an empty result that keeps its columns.
        df = DataFrame(DBInterface.execute(session, "SELECT number, toString(number) AS s FROM numbers(25000) SETTINGS max_block_size = 1000"))
        @test nrow(df) == 25000 && df.s[end] == "24999" && df.number == 0:24999
        df = DataFrame(DBInterface.execute(session, "SELECT number, toString(number) AS s FROM numbers(3) WHERE 0"))
        @test nrow(df) == 0 && names(df) == ["number", "s"]

        # Arrow output is not compressed within the process.
        @test query(session, "SELECT getSetting('output_format_arrow_compression_method')"; format = "TSV") == "none\n"

        @test_throws ChDBError DBInterface.execute(session, "SELEC 1")
        @test_throws ArgumentError DBInterface.execute(session, "SELECT 1", [1])

        s = DBInterface.connect(Session)
        @test isopen(s) && s.temporary
        DBInterface.close!(s)
        @test !isopen(s)
    end

    @testset "more result types" begin
        session = LibChDB.default_session()
        df = DataFrame(DBInterface.execute(session, """
            SELECT toUInt64(18446744073709551615) AS u64, toDecimal128(-1.5, 3) AS d128, NULL AS nothing,
                   [NULL, 'x'] AS an, CAST((1, 'v'), 'Tuple(k UInt8, w String)') AS nt, '{"a":1}'::JSON AS j"""))
        @test df.u64 == [typemax(UInt64)]
        @test df.d128 ≈ [-1.5]
        @test isequal(df.nothing, [missing])
        @test isequal(df.an[1], [missing, "x"])
        @test df.nt[1] == (k = 0x01, w = "v")
        # A type without a layout of its own comes as its text.
        @test df.j == ["{\"a\":1}"]
        df = DataFrame(DBInterface.execute(session, "CREATE TABLE IF NOT EXISTS ddl_t (x UInt8) ENGINE = Memory"))
        @test size(df) == (0, 0)
        query(session, "DROP TABLE ddl_t")
    end

    @testset "register" begin
        session = LibChDB.default_session()
        rows(sql) = DataFrame(DBInterface.execute(session, sql))
        df = DataFrame(i = [1, missing, 3], f = [1.5, 2.5, -0.0], b = [true, missing, false], u8 = UInt8[1, 2, 255],
            s = ["a", missing, "café 中文"], d = [Date(2024, 3, 1), missing, Date(1900, 1, 1)],
            t = [DateTime(2024, 1, 2, 3, 4, 5, 678), missing, DateTime(1970)],
            p = PooledArray(["x", "y", "x"]), c = categorical(["u", missing, "v"]), n = [missing, missing, missing])
        LibChDB.register("reg_types", df)
        described = split(query(session, "DESCRIBE reg_types"; format = "TSVRaw"), '\n'; keepempty = false)
        types = [join(split(line, '\t')[1:2], '\t') for line in described]
        @test types == ["i\tNullable(Int64)", "f\tFloat64", "b\tNullable(Bool)", "u8\tUInt8", "s\tNullable(String)",
            "d\tNullable(Date32)", "t\tNullable(DateTime64(3, 'UTC'))", "p\tLowCardinality(String)",
            "c\tLowCardinality(Nullable(String))", "n\tNullable(Nothing)"]
        out = rows("SELECT * FROM reg_types")
        for name in ["i", "f", "b", "u8", "s", "d", "t", "n"]
            @test isequal(out[!, name], df[!, name])
        end
        @test out.p == ["x", "y", "x"]
        @test isequal(out.c, ["u", missing, "v"])

        # Queries read a registered table any number of times, also twice in one query.
        @test query(session, "SELECT sum(u8) FROM reg_types") == "258\n"
        @test query(session, "SELECT sum(u8) FROM reg_types") == "258\n"
        @test query(session, "SELECT count() FROM reg_types AS a JOIN reg_types AS b ON a.u8 = b.u8") == "3\n"

        # The table is copied when it is registered.
        df.u8[1] = 100
        @test query(session, "SELECT sum(u8) FROM reg_types") == "258\n"
        LibChDB.unregister("reg_types")
        @test_throws ChDBError query(session, "SELECT * FROM reg_types")
        LibChDB.unregister("reg_types")  # not registered: nothing to do

        # Many rows read on several threads, row tables and an empty table.
        LibChDB.register("reg_big", DataFrame(x = 1:2_500_000, s = string.(1:2_500_000)))
        @test query(session, "SELECT count(), sum(x), max(length(s)) FROM reg_big") == "2500000,3125001250000,7\n"
        @test rows("SELECT x FROM reg_big ORDER BY x").x == 1:2_500_000
        LibChDB.register(session, "reg_rows", [(a = 1, b = "x"), (a = 2, b = "y")])
        @test query(session, "SELECT sum(a), max(b) FROM reg_rows") == "3,\"y\"\n"
        LibChDB.register("reg_empty", DataFrame(x = Int[], s = String[]))
        @test query(session, "SELECT count() FROM reg_empty") == "0\n"
        foreach(LibChDB.unregister, ["reg_big", "reg_rows", "reg_empty"])

        # Names, overwrite, SQL's DROP and invalid tables.
        LibChDB.register("reg_name", DataFrame(x = [1]))
        @test_throws ChDBError LibChDB.register("reg_name", DataFrame(x = [2]))
        LibChDB.register("reg_name", DataFrame(x = [3]); overwrite = true)
        @test query(session, "SELECT x FROM reg_name") == "3\n"
        query(session, "DROP TABLE reg_name")
        LibChDB.unregister("reg_name")
        @test_throws ArgumentError LibChDB.register("reg_bad", DataFrame(z = [1 + 2im]))
        @test_throws ArgumentError LibChDB.register("reg_bad", DataFrame())
        @test_throws ArgumentError LibChDB.register("reg_bad", 42)
    end

    @testset "register and sessions" begin
        dir = mktempdir()
        a = Session(dir)
        b = Session(dir)
        LibChDB.register(a, "reg_mine", DataFrame(x = [1, 2]))
        @test query(a, "SELECT sum(x) FROM reg_mine") == "3\n"
        # A table belongs to its session.
        @test_throws ChDBError query(b, "SELECT sum(x) FROM reg_mine")
        LibChDB.register(b, "reg_mine", DataFrame(x = [10]))
        close(a)
        @test query(b, "SELECT sum(x) FROM reg_mine") == "10\n"
        @test_throws ChDBError LibChDB.register(a, "reg_other", DataFrame(x = [1]))
        finalize(b)  # what the garbage collector does
        @test !isopen(b)
    end

    @testset "sessions" begin
        s = Session()
        @test isopen(s)
        @test s.temporary && isdir(s.path)
        @test occursin("temporary", sprint(show, s))
        query(s, "CREATE TABLE t (id UInt32, s String) ENGINE = MergeTree ORDER BY id")
        query(s, "INSERT INTO t VALUES (1, 'a'), (2, 'b')")
        @test query(s, "SELECT count(), max(s) FROM t") == "2,\"b\"\n"
        query(s, "SET max_threads = 3")
        @test query(s, "SELECT getSetting('max_threads')") == "3\n"
        # Sessions on other paths, and the default one, are open alongside it,
        # each with its own tables.
        other = Session()
        @test_throws ChDBError query(other, "SELECT count() FROM t")
        close(other)
        @test_throws ChDBError query("SELECT count() FROM t")
        close(s)
        @test !isopen(s)
        @test !isdir(s.path)
        @test occursin("closed", sprint(show, s))
        close(s)  # closing twice is fine
        @test_throws ChDBError query(s, "SELECT 1")

        # Tables on a session path, in Unicode here, persist after it closes.
        dir = joinpath(mktempdir(), "数据 é")
        s = Session(dir)
        query(s, "CREATE TABLE kept (x UInt64) ENGINE = MergeTree ORDER BY x")
        query(s, "INSERT INTO kept SELECT number FROM numbers(100)")
        close(s)
        @test isdir(dir)
        s = Session(dir)
        @test query(s, "SELECT sum(x) FROM kept") == "4950\n"
        # Two sessions on one path share its tables.
        other = Session(dir)
        query(s, "CREATE TABLE shared (x UInt8) ENGINE = Memory")
        query(s, "INSERT INTO shared VALUES (7)")
        @test query(other, "SELECT x FROM shared") == "7\n"
        close(other)
        close(s)

        # A garbage-collected temporary session's directory goes with the next session.
        s = Session()
        dir = s.path
        finalize(s)  # what the garbage collector does
        @test !isopen(s)
        @test isdir(dir)
        s = Session()
        @test !isdir(dir)
        close(s)

        if Sys.iswindows()
            # So does one Windows could not delete, because a file in it was open.
            s = Session()
            dir = s.path
            file = open(joinpath(dir, "open"), "w")
            close(s)
            @test isdir(dir)
            close(file)
            close(Session())
            @test !isdir(dir)
        end

        # The default session is in memory, and is a new one after closing.
        query("CREATE TABLE IF NOT EXISTS default_t (x UInt8) ENGINE = Memory")
        query("INSERT INTO default_t VALUES (1)")
        @test query("SELECT count() FROM default_t") == "1\n"
        LibChDB.close_default_session()
        @test_throws ChDBError query("SELECT count() FROM default_t")
    end

    @testset "exit" begin
        # Julia runs atexit hooks last in, first out, so a hook registered before
        # the engine loaded runs after LibChDB's, which has closed every connection.
        # Its query must get an error, not a freed connection.
        code = """
            using LibChDB
            const S = Ref{Any}(nothing)
            atexit() do
                try
                    query(S[], "SELECT 1")
                    println("no error")
                catch e
                    println(e isa ChDBError ? e.msg : "unexpected: " * sprint(showerror, e))
                end
            end
            S[] = LibChDB.default_session()
            query(S[], "SELECT 1")
            """
        out = read(`$(Base.julia_cmd()) --startup-file=no --project=$(Base.active_project()) -e $code`, String)
        @test occursin("the session is closed", out)
    end
end
