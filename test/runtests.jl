# Self-check of the selector on a throwaway git repository with a hand-written map:
#     julia --startup-file=no --project=. -e 'using Pkg; Pkg.test()'   (from the package's directory)
using Test
using Fallout:
    Fallout,
    executed_positions,
    lcov_files,
    merge_maps,
    parse_ranges,
    ranges_text,
    read_map,
    retest_pattern,
    runner_arguments,
    select_testsets

const PACKAGE = """
module P
"A thing."
struct S
    a::Int
end
f(x) = x + 1
function g(x::Int)
    return 2x
end
h(s::S) = s.a
unused(x) = x
end
"""

const TESTS = """
using Test
helper() = 1
@testset "runs f" begin
    @test P.f(1) == 2
end
@testset "runs g" begin
    @test P.g(1) == 2
end
@testset "uses S" begin
    @test P.h(P.S(1)) == 1
end
@testset "helper user" begin
    @test helper() == 1
end
"""

function git_run(root::AbstractString, args::AbstractString...)::String
    command = `git -C $root -c user.name=check -c user.email=check@example.com -c core.hooksPath=/dev/null $(collect(args))`
    return read(command, String)
end

function write_file(
        root::AbstractString,
        path::AbstractString,
        text::AbstractString,
    )::Nothing
    mkpath(dirname(joinpath(root, path)))
    write(joinpath(root, path), text)
    return nothing
end

"A repository holding the package and its tests at one commit, and a map built from it."
function fixture(root::AbstractString)::String
    git_run(root, "init", "-q")
    write_file(root, "Project.toml", "name = \"P\"\n")
    write_file(root, "src/P.jl", PACKAGE)
    write_file(root, "test/runtests.jl", TESTS)
    git_run(root, "add", "-A")
    git_run(root, "commit", "-q", "-m", "base")
    commit = strip(git_run(root, "rev-parse", "HEAD"))
    map = """
    [meta]
    commit = "$commit"
    tests = "test/runtests.jl"
    runner = "test/retest.jl"
    sources = ["src"]
    [definitions]
    "src/P.jl" = ["f(x)", "g(x::Int)", "h(s::S)", "unused(x)"]
    [testsets."runs f"]
    status = "ok"
    ms = 1
    functions = { "src/P.jl" = "1" }
    [testsets."runs g"]
    status = "ok"
    ms = 1
    functions = { "src/P.jl" = "2" }
    [testsets."uses S"]
    status = "ok"
    ms = 1
    functions = { "src/P.jl" = "3" }
    [testsets."helper user"]
    status = "ok"
    ms = 1
    functions = {}
    """
    write_file(root, "map.toml", map)
    write_file(root, ".gitignore", "map.toml\n.gitignore\n")
    return commit
end

"The selection after replacing `old` by `new` in `path` (working tree, not committed)."
function selected_after(
        root::AbstractString,
        path::AbstractString,
        old::AbstractString,
        new::AbstractString,
    )::Fallout.Selection
    original = read(joinpath(root, path), String)
    @assert occursin(old, original)
    write_file(root, path, replace(original, old => new))
    map = read_map(joinpath(root, "map.toml"))
    try
        return select_testsets(root, map, map.commit, "")
    finally
        write_file(root, path, original)
    end
end

names_in(selection::Fallout.Selection)::Vector{String} = sort(
    unique(
        first.(selection.reasons),
    )
)

"The text `command` prints to standard output when run through `Fallout.main`."
function printed(command::AbstractVector{<:AbstractString})::String
    path, io = mktemp()
    # fatou-ignore discouraged-function: this is the `redirect_stdout(f, io)` form, with a named `f`
    redirect_stdout(Fallout.main ∘ Returns(command), io)
    close(io)
    return read(path, String)
end

@testset "selector" begin
    root = mktempdir()
    fixture(root)

    @test names_in(selected_after(root, "src/P.jl", "x + 1", "x + 2")) == ["runs f"]
    @test isempty(
        names_in(
            selected_after(
                root,
                "src/P.jl",
                "\"A thing.\"",
                "\"Another thing.\"",
            )
        )
    )
    @test isempty(
        names_in(
            selected_after(
                root,
                "src/P.jl",
                "f(x) = x + 1",
                "f(x) = x + 1 # note",
            )
        )
    )

    struct_change = selected_after(root, "src/P.jl", "a::Int", "a::Float32")
    @test names_in(struct_change) == ["uses S"]

    dispatch = selected_after(
        root,
        "src/P.jl",
        "function g(x::Int)",
        "function g(x::Integer)",
    )
    @test names_in(dispatch) == ["runs g"]
    @test any(occursin("dispatch", last(pair)) for pair in dispatch.reasons)

    unused_change = selected_after(root, "src/P.jl", "unused(x) = x", "unused(x) = 2x")
    @test isempty(names_in(unused_change))
    @test length(unused_change.uncovered) == 1

    @test names_in(
        selected_after(
            root,
            "test/runtests.jl",
            "P.g(1) == 2",
            "P.g(2) == 4",
        )
    ) ==
        ["runs g"]
    @test names_in(
        selected_after(
            root,
            "test/runtests.jl",
            "helper() = 1",
            "helper() = 2",
        )
    ) ==
        ["helper user"]

    full = selected_after(
        root,
        "Project.toml",
        "name = \"P\"",
        "name = \"P\"\nversion = \"0.1.0\"",
    )
    @test names_in(full) == ["helper user", "runs f", "runs g", "uses S"]
    @test !isempty(full.full)

    @test_throws "cannot parse" selected_after(root, "src/P.jl", "x + 1", "x + )")

    # A line break between tokens can change the code: `return\n2x` returns nothing.
    @test names_in(selected_after(root, "src/P.jl", "return 2x", "return\n2x")) ==
        ["runs g"]
    @test isempty(
        names_in(
            selected_after(
                root,
                "src/P.jl",
                "    return 2x",
                "\n    return 2x",
            )
        )
    )
    operator = selected_after(
        root,
        "src/P.jl",
        "unused(x) = x",
        "unused(x) = x\nBase.:(==)(a::S, b::S) = true",
    )
    @test names_in(operator) == ["helper user", "runs f", "runs g", "uses S"]
end

@testset "an in-memory edit selects what the same edit on disk selects" begin
    root = mktempdir()
    fixture(root)
    selector = Fallout.EditSelector(root; map = "map.toml", build = false)
    edits = [
        "x + 1" => "x + 2",
        "x + 1" => "x - 1",
        "\"A thing.\"" => "\"Another thing.\"",
        "f(x) = x + 1" => "f(x) = x + 1 # note",
        "a::Int" => "a::Float32",
        "function g(x::Int)" => "function g(x::Integer)",
        "unused(x) = x" => "unused(x) = 2x",
        "return 2x" => "return\n2x",
        "return 2x" => "return nothing",
        "    return 2x\n" => "",
        "    return 2x" => "\n    return 2x",
        "h(s::S) = s.a\n" => "",
        "unused(x) = x" => "unused(x) = x\nBase.:(==)(a::S, b::S) = true",
        "unused(x) = x" => "unused(x) = x\nnewfunction(y) = y",
        # A NUL byte in a string: git would call the file binary and give no hunks.
        "x + 1" => "x + sizeof(\"\0\")",
    ]
    for (old, new) in edits
        edited = replace(PACKAGE, old => new)
        on_disk = selected_after(root, "src/P.jl", old, new)
        in_memory = Fallout.select_edit(selector, "src/P.jl", edited)
        @test (old => names_in(in_memory)) == (old => names_in(on_disk))
        @test in_memory.uncovered == on_disk.uncovered
        @test in_memory.lacking == on_disk.lacking
        @test Fallout.testset_names(in_memory) == names_in(in_memory)
    end
    @test isempty(Fallout.select_edit(selector, "src/P.jl", PACKAGE).reasons)
    @test Fallout.testset_names(selector) == ["helper user", "runs f", "runs g", "uses S"]
    @test_throws "cannot parse" Fallout.select_edit(selector, "src/P.jl", replace(PACKAGE, "x + 1" => "x + )"))
    @test_throws "not a source file" Fallout.select_edit(selector, "test/runtests.jl", TESTS)

    # The hunks come from git, as `select`'s do.
    @test Fallout.text_hunks(root, "a\nb\nc\n", "a\nb\nc\n") == Fallout.Hunk[]
    # Text holding a NUL byte is still diffed as text.
    nul = only(Fallout.text_hunks(root, "a\0b\n", "a\0c\n"))
    @test (nul.old_first, nul.old_count, nul.new_first, nul.new_count) == (1, 1, 1, 1)
    @test names_in(Fallout.select_edit(selector, "src/P.jl", replace(PACKAGE, "x + 1" => "x + sizeof(\"\0\")"))) == ["runs f"]
    insertion = only(Fallout.text_hunks(root, "a\nc\n", "a\nb\nc\n"))
    @test (insertion.old_first, insertion.old_count, insertion.new_first, insertion.new_count) == (1, 0, 2, 1)
    deletion = only(Fallout.text_hunks(root, "a\nb\nc\n", "a\nc\n"))
    @test (deletion.old_first, deletion.old_count, deletion.new_first, deletion.new_count) == (2, 1, 1, 0)
    @test deletion.removed == ["b"]
    two = Fallout.text_hunks(root, "a\nb\nc\nd\ne\n", "A\nb\nc\nd\nE\n")
    @test [(hunk.old_first, hunk.new_first) for hunk in two] == [(1, 1), (5, 5)]
end

@testset "an edit to a tree that changed since the map's commit selects what select does" begin
    root = mktempdir()
    fixture(root)
    # The working tree already changes f; the map's coverage is of its commit.
    write_file(root, "src/P.jl", replace(PACKAGE, "x + 1" => "x + 2"))
    selector = Fallout.EditSelector(root; map = "map.toml", build = false)
    edited = replace(PACKAGE, "x + 1" => "x + 2", "return 2x" => "return 3x")
    in_memory = Fallout.select_edit(selector, "src/P.jl", edited)
    @test names_in(in_memory) == ["runs f", "runs g"]
    on_disk = selected_after(root, "src/P.jl", "return 2x", "return 3x")
    @test names_in(in_memory) == names_in(on_disk)
    # Editing the file back to the map's commit leaves nothing changed.
    @test isempty(Fallout.select_edit(selector, "src/P.jl", PACKAGE).reasons)
    # An uncommitted change to a test is part of every edit's selection too.
    write_file(root, "test/runtests.jl", replace(TESTS, "P.g(1) == 2" => "P.g(2) == 4"))
    write_file(root, "src/P.jl", PACKAGE)
    tested = Fallout.EditSelector(root; map = "map.toml", build = false)
    @test names_in(Fallout.select_edit(tested, "src/P.jl", replace(PACKAGE, "x + 1" => "x + 2"))) ==
        ["runs f", "runs g"]
    # A map whose commit is gone cannot be compared with the working tree.
    write_file(root, "gone.toml", replace(read(joinpath(root, "map.toml"), String), r"commit = \"[0-9a-f]+\"" => "commit = \"$("0"^40)\""))
    @test_throws "not in the repository" Fallout.EditSelector(root; map = "gone.toml", build = false)
    # An environment change runs the full suite, whatever the edit.
    write_file(root, "Project.toml", "name = \"P\"\nversion = \"0.1.0\"\n")
    full = Fallout.select_edit(Fallout.EditSelector(root; map = "map.toml", build = false), "src/P.jl", PACKAGE)
    @test !isempty(full.full)
    @test names_in(full) == ["helper user", "runs f", "runs g", "uses S"]
end

@testset "an import changes the names it stops importing, not the ones it starts importing" begin
    root = mktempdir()
    commit = fixture(root)
    # `h` mentions `S`: an import of `S` reaches it only by dropping the name.
    @test isempty(
        names_in(
            selected_after(
                root,
                "src/P.jl",
                "module P\n",
                "module P\nusing Q: S\n",
            )
        )
    )

    write_file(root, "src/P.jl", replace(PACKAGE, "module P\n" => "module P\nusing Q: S\n"))
    git_run(root, "commit", "-q", "-am", "import S")
    imported = strip(git_run(root, "rev-parse", "HEAD"))
    write_file(
        root,
        "map.toml",
        replace(read(joinpath(root, "map.toml"), String), commit => imported),
    )
    @test names_in(selected_after(root, "src/P.jl", "using Q: S\n", "")) == ["uses S"]
    @test isempty(
        names_in(
            selected_after(
                root,
                "src/P.jl",
                "using Q: S\n",
                "using Q: S, T\n",
            )
        )
    )
end

@testset "pattern and coverage records" begin
    pattern = Regex(retest_pattern(["a (b)", "c.d"]))
    @test occursin(pattern, "/a (b)")
    @test occursin(pattern, "/a (b)/inner")
    @test occursin(pattern, "/c.d")
    @test !occursin(pattern, "/a (b) more")
    @test !occursin(pattern, "/cxd")
    @test !occursin(pattern, "/x/a (b)")

    @test ranges_text([9, 1, 2, 3, 5, 9]) == "1-3,5,9"
    @test parse_ranges("1-3,5,9") == [1:3, 5:5, 9:9]

    root = mktempdir()
    tracefile = "SF:$root/src/a.jl\nDA:1,1\nDA:2,0\nDA:3,4\nend_of_record\nSF:/elsewhere/b.jl\nDA:1,1\nend_of_record\n"
    @test lcov_files(tracefile, root, ["src"]) == Dict("src/a.jl" => [1, 3])
    @test executed_positions([6, 8, 9], [6:6, 7:9, 10:10]) == "1-2"
end

function shard_map(commit::AbstractString, testset::AbstractString)::String
    return """
    [meta]
    commit = "$commit"
    tests = "test/runtests.jl"
    runner = "test/retest.jl"
    sources = ["src"]
    [definitions]
    "src/P.jl" = ["f(x)", "g(x::Int)"]
    [testsets."$testset"]
    status = "ok"
    ms = 1
    functions = { "src/P.jl" = "1" }
    """
end

@testset "shard merge" begin
    root = mktempdir()
    write(joinpath(root, "one.toml"), shard_map("c0ffee", "runs f"))
    write(joinpath(root, "two.toml"), shard_map("c0ffee", "runs g"))
    write(joinpath(root, "again.toml"), shard_map("c0ffee", "runs g"))
    write(joinpath(root, "other.toml"), shard_map("beef", "uses S"))
    merge_maps(
        joinpath(root, "map.toml"),
        [joinpath(root, "one.toml"), joinpath(root, "two.toml")],
    )
    @test sort(collect(keys(read_map(joinpath(root, "map.toml")).testsets))) ==
        ["runs f", "runs g"]
    @test_throws "more than one shard" merge_maps(
        joinpath(root, "map.toml"),
        [joinpath(root, "two.toml"), joinpath(root, "again.toml")],
    )
    @test_throws "another commit" merge_maps(
        joinpath(root, "map.toml"),
        [joinpath(root, "one.toml"), joinpath(root, "other.toml")],
    )
    @test read_map(joinpath(root, "one.toml")).project == "."
    write(
        joinpath(root, "nested.toml"),
        replace(
            shard_map("c0ffee", "uses S"),
            "[definitions]" => "project = \"test\"\n[definitions]",
        ),
    )
    @test read_map(joinpath(root, "nested.toml")).project == "test"
    @test_throws "other files" merge_maps(
        joinpath(root, "map.toml"),
        [joinpath(root, "one.toml"), joinpath(root, "nested.toml")],
    )
end

@testset "identity survives an unrelated edit above a covered function" begin
    root = mktempdir()
    fixture(root)
    write_file(
        root,
        "src/P.jl",
        replace(PACKAGE, "f(x) = x + 1" => "extra(x) = x\nf(x) = x + 1"),
    )
    git_run(root, "commit", "-q", "-a", "-m", "unrelated edit above f")
    base = strip(git_run(root, "rev-parse", "HEAD"))
    map = read_map(joinpath(root, "map.toml"))
    write_file(
        root,
        "src/P.jl",
        replace(read(joinpath(root, "src/P.jl"), String), "x + 1" => "x + 2"),
    )
    @test names_in(select_testsets(root, map, base, "")) == ["runs f"]
end

@testset "functions the map lacks and functions that moved" begin
    root = mktempdir()
    fixture(root)
    fresh = selected_after(root, "src/P.jl", "unused(x) = x", "unused(x) = x\nfresh(x) = x")
    @test isempty(names_in(fresh))
    @test any(occursin("`fresh`", line) for line in fresh.uncovered)

    write_file(root, "src/P.jl", replace(PACKAGE, "h(s::S) = s.a\n" => "extra(x) = x\n"))
    write_file(root, "src/Q.jl", "h(s::S) = s.a\n")
    git_run(root, "add", "-A")
    git_run(root, "commit", "-q", "-m", "move h to Q.jl, add extra")
    base = strip(git_run(root, "rev-parse", "HEAD"))
    map = read_map(joinpath(root, "map.toml"))

    write_file(root, "src/Q.jl", "h(s::S) = s.a + 1\n")
    @test names_in(select_testsets(root, map, base, "")) == ["uses S"]

    write_file(root, "src/Q.jl", "h(s::S) = s.a\n")
    write_file(
        root,
        "src/P.jl",
        replace(
            read(joinpath(root, "src/P.jl"), String),
            "extra(x) = x" => "extra(x) = 2x",
        ),
    )
    lacking = select_testsets(root, map, base, "")
    @test isempty(names_in(lacking))
    @test any(occursin("`extra`", line) for line in lacking.uncovered)
end

"The text `main(args)` prints to stdout."
function printed_by_main(args::AbstractVector{<:AbstractString})::String
    path = tempname()
    open(path, "w") do io
        redirect_stdout(io) do
            Fallout.main(args)
        end
    end
    return read(path, String)
end

@testset "select diffs against the map's commit" begin
    root = mktempdir()
    first_commit = fixture(root)
    extended = replace(PACKAGE, "f(x) = x + 1" => "extra(x) = x\nf(x) = x + 1")
    write_file(root, "src/P.jl", extended)
    git_run(root, "commit", "-q", "-a", "-m", "trunk moves on after the map")
    git_run(root, "checkout", "-q", "-b", "topic")
    write_file(root, "src/P.jl", replace(extended, "x + 1" => "x + 2"))
    git_run(root, "commit", "-q", "-a", "-m", "topic edits f")
    arguments = ["select", "--root", root, "--map", joinpath(root, "map.toml"), "--to", "topic"]

    # The trunk commit after the map adds `extra`, so the map's commit sees two changes.
    text = printed_by_main(arguments)
    @test occursin("diff $(first(first_commit, 12)) ->", text)
    @test occursin("selected 1 testsets\n  runs f  <- runs changed `f`", text)
    @test occursin("map lacks 1 of 2 changed functions", text)

    explicit = printed_by_main(vcat(arguments, ["--base", "topic~1"]))
    @test occursin("map lacks 0 of 1 changed functions", explicit)
    @test_throws "no --trunk" Fallout.main(vcat(arguments, ["--trunk", "main"]))
end

@testset "a name is a static-analysis helper only when every definition of it is" begin
    root = mktempdir()
    fixture(root)
    helpers = """
    scan_sources() = readdir("src")
    struct Wrapped
        value::Int
    end
    Wrapped(value::Float64) = error("leak: ", scan_sources())
    """
    write_file(root, "test/helpers.jl", helpers)
    tests = replace(TESTS, "using Test\n" => "using Test\ninclude(\"helpers.jl\")\n") *
        """
        @testset "scans" begin
            @test !isempty(scan_sources())
        end
        @testset "wraps" begin
            @test Wrapped(1).value == 1
        end
        """
    write_file(root, "test/runtests.jl", tests)
    git_run(root, "add", "-A")
    git_run(root, "commit", "-q", "-m", "helpers")
    base = strip(git_run(root, "rev-parse", "HEAD"))
    write_file(
        root,
        "src/P.jl",
        replace(PACKAGE, "unused(x) = x" => "unused(x) = x # note\nother(x) = x"),
    )
    selection = select_testsets(root, read_map(joinpath(root, "map.toml")), base, "")
    static = sort(
        [
            first(pair)
                for pair in selection.reasons
                if startswith(last(pair), "static analysis")
        ]
    )
    @test static == ["scans"]
end

@testset "macro names are identifiers on every supported Julia" begin
    items = Fallout.source_items("@testset \"t\" begin\n    @check x\nend\n", "macros.jl")
    @test only(items).kind == :testset
    @test "check" in only(items).mentions
end

"A repository whose test files are suites of their own, and a map built from it with `--suites test`."
function suite_fixture(root::AbstractString)::String
    git_run(root, "init", "-q")
    write_file(root, "Project.toml", "name = \"P\"\n")
    write_file(root, "src/P.jl", PACKAGE)
    write_file(root, "test/runtests.jl", "for suite in ARGS\n    include(suite)\nend\n")
    write_file(root, "test/support/helper.jl", "helper() = 1\n")
    write_file(
        root,
        "test/a/test_f.jl",
        "using Test\n@testset \"f\" begin\n    @test P.f(1) == 2\nend\n",
    )
    write_file(
        root,
        "test/test_g.jl",
        "using Test\ninclude(\"support/helper.jl\")\n@testset \"g\" begin\n    @test P.g(helper()) == 2\nend\n",
    )
    write_file(root, "test/test_h.jl", "include(\"support/setup.jl\")\n")
    write_file(
        root,
        "test/support/setup.jl",
        "using Test\nsetup() = 1\n@testset \"inner\" begin\n    @test setup() == 1\nend\n",
    )
    git_run(root, "add", "-A")
    git_run(root, "commit", "-q", "-m", "base")
    commit = strip(git_run(root, "rev-parse", "HEAD"))
    map = """
    [meta]
    commit = "$commit"
    tests = "test/runtests.jl"
    runner = "test/runtests.jl"
    suites = "test"
    suite_pattern = '^test_.*\\.jl\$'
    sources = ["src"]
    [definitions]
    "src/P.jl" = ["f(x)", "g(x::Int)", "h(s::S)", "unused(x)"]
    [testsets."a/test_f.jl"]
    status = "ok"
    ms = 1
    functions = { "src/P.jl" = "1" }
    [testsets."test_g.jl"]
    status = "ok"
    ms = 1
    functions = { "src/P.jl" = "2" }
    [testsets."test_h.jl"]
    status = "ok"
    ms = 1
    functions = {}
    """
    write_file(root, "map.toml", map)
    write_file(root, ".gitignore", "map.toml\n.gitignore\n")
    return commit
end

@testset "the options of a build tell where the testsets are" begin
    root = mktempdir()
    write_file(root, "test/items/a_tests.jl", "")
    described(tests::String, suites::String)::Tuple{Symbol, String} =
        (layout = Fallout.Layout(root; tests, suites, suite_pattern = "_tests"); (layout.kind, Fallout.tests_directory(layout)))
    @test described("test/runtests.jl", "") == (:entry, "test")
    @test described("test/items", "") == (:items, "test/items")
    @test described("test/runtests.jl", "test/suites") == (:suites, "test/suites")
end

@testset "suite files are testsets, run by path" begin
    root = mktempdir()
    suite_fixture(root)
    @test read_map(joinpath(root, "map.toml")).layout.suites == "test"

    @test names_in(selected_after(root, "src/P.jl", "x + 1", "x + 2")) == ["a/test_f.jl"]
    @test names_in(selected_after(root, "src/P.jl", "return 2x", "return 3x")) ==
        ["test_g.jl"]

    edited = selected_after(root, "test/a/test_f.jl", "P.f(1) == 2", "P.f(2) == 3")
    @test names_in(edited) == ["a/test_f.jl"]
    @test any(occursin("edited suite", last(pair)) for pair in edited.reasons)
    @test isempty(
        names_in(
            selected_after(
                root,
                "test/a/test_f.jl",
                "using Test\n",
                "using Test # note\n",
            )
        )
    )

    @test names_in(
        selected_after(
            root,
            "test/support/helper.jl",
            "helper() = 1",
            "helper() = 2",
        )
    ) ==
        ["test_g.jl"]

    write_file(root, "test/test_new.jl", "@testset \"new\" begin\nend\n")
    write_file(root, "test/not_a_suite.jl", "x = 1\n")
    map = read_map(joinpath(root, "map.toml"))
    fresh = select_testsets(root, map, map.commit, "")
    @test names_in(fresh) == ["test_new.jl"]
    rm(joinpath(root, "test/test_new.jl"))
    rm(joinpath(root, "test/not_a_suite.jl"))

    runner = selected_after(
        root,
        "test/runtests.jl",
        "include(suite)",
        "include(joinpath(@__DIR__, suite))",
    )
    @test names_in(runner) == ["a/test_f.jl", "test_g.jl", "test_h.jl"]
    @test !isempty(runner.full)

    # A helper the suite runs only through an include, and a testset inside it, belong to the suite.
    @test names_in(
        selected_after(
            root,
            "test/support/setup.jl",
            "setup() = 1",
            "setup() = 2",
        )
    ) ==
        ["test_h.jl"]

    @test runner_arguments(map.layout, ["a/test_f.jl", "test_g.jl"]) ==
        ["a/test_f.jl", "test_g.jl"]
end

@testset "an include of one named file is no scan of the package" begin
    scans(body) = Fallout.static_item(only(Fallout.source_items("@testset \"t\" begin\n    $body\nend\n", "t.jl")))
    @test !scans("include(joinpath(pkgdir(P), \"scripts\", \"a.jl\"))")
    @test !scans("include(joinpath(dirname(dirname(pathof(P))), \"a.jl\"))")
    @test scans("read(joinpath(pkgdir(P), \"src\", \"P.jl\"), String)")
    @test scans("include(joinpath(pkgdir(P), \"a.jl\")); pkgdir(P)")
    @test scans("include(joinpath(pkgdir(P), \"a.jl\")); names(P; all = true)")
    @test scans("include(joinpath(pkgdir(P), \"\$name.jl\"))")
    @test scans("include(joinpath(pkgdir(P), \"a.jl\")); readdir(\".\")")
end

"The names that `selected_after` selects."
function selected_names(root::AbstractString, path::AbstractString, old::AbstractString, new::AbstractString)::Vector{String}
    return names_in(selected_after(root, path, old, new))
end

"""
A repository whose suite is a directory of `@testitem`s, with a source that reads a data file
and a script that a test item includes.
"""
function test_item_fixture(root::AbstractString)::Nothing
    git_run(root, "init", "-q")
    write_file(root, "Project.toml", "name = \"P\"\n")
    write_file(root, "src/P.jl", "module P\nf(x) = x + 1\nrows() = readlines(\"data/rows.csv\")\nconst LABELS = read(\"data/labels.csv\", String)\nlabels() = LABELS\n__init__() = nothing\nend\n")
    write_file(root, "data/rows.csv", "1\n")
    write_file(root, "data/labels.csv", "a\n")
    write_file(root, "data/unread.csv", "1\n")
    write_file(root, "scripts/inner.jl", "inner() = 1\n")
    write_file(root, "scripts/outer.jl", "include(\"inner.jl\")\n")
    write_file(root, "test/runtests.jl", "run_items() = nothing\n")
    write_file(root, "test/syntax.jl", "#=\n@testitem\n=#\nf( = 1 \"@testsetup\"\n")
    write_file(root, "test/setups.jl", "@testsetup module Shared\nusing Test\nvalue() = 1\nother() = 1\nconst READY = true\nstruct Unused\n    field::Int\nend\nend\n@testmodule Lent begin\nlent() = 1\nend\n@testsnippet Snippet begin\nsnippet = 1\nend\n")
    write_file(
        root,
        "test/a_tests.jl",
        """
        @testitem "f" tags = [:fast] begin
            @test P.f(1) == 2
        end
        @testitem "shared" setup = [Shared] begin
            @test Shared.value() == 1
        end
        @testitem "lent" setup = [Lent] begin
            @test Lent.lent() == 1
        end
        """,
    )
    write_file(
        root,
        "test/sub/b_tests.jl",
        """
        @testitem "snippet" setup = [Snippet] begin
            @test snippet == 1
        end
        @testitem "rows" begin
            @test P.rows() == ["1"]
        end
        @testitem "labels" begin
            @test P.labels() == "a\\n"
        end
        @testitem "script" begin
            include("../../scripts/outer.jl")
        end
        @testitem "syntax" begin
            @test_throws Meta.ParseError include("../syntax.jl")
        end
        @testitem "package script" begin
            include(joinpath(pkgdir(P), "scripts", "outer.jl"))
        end
        """,
    )
    git_run(root, "add", "-A")
    git_run(root, "commit", "-q", "-m", "base")
    commit = strip(git_run(root, "rev-parse", "HEAD"))
    reached = ["f" => "1", "rows" => "2", "labels" => "3", "shared" => "", "lent" => "", "snippet" => "", "script" => "", "package script" => "", "syntax" => ""]
    entries = [
        "[testsets.\"$name\"]\nstatus = \"ok\"\nms = 1\nfunctions = { \"src/P.jl\" = \"$positions\" }\n"
            for (name, positions) in reached
    ]
    write_file(
        root,
        "map.toml",
        """
        [meta]
        commit = "$commit"
        layout = "items"
        tests = "test"
        runner = "test/runtests.jl"
        sources = ["src"]
        [definitions]
        "src/P.jl" = ["f(x)", "rows()", "labels()", "__init__()"]
        """ * join(entries),
    )
    write_file(root, ".gitignore", "map.toml\n.gitignore\n")
    return nothing
end

@testset "test items of a directory are testsets, their setups are helpers" begin
    root = mktempdir()
    test_item_fixture(root)
    every = ["f", "labels", "lent", "package script", "rows", "script", "shared", "snippet", "syntax"]

    @test selected_names(root, "src/P.jl", "x + 1", "x + 2") == ["f"]
    @test selected_names(root, "test/runtests.jl", "nothing", "missing") == every
    @test selected_names(root, "test/a_tests.jl", "P.f(1) == 2", "P.f(2) == 3") == ["f"]
    @test selected_names(root, "test/a_tests.jl", "P.f(1) == 2", "P.f(1) == 2 # note") == String[]
    @test selected_names(root, "test/setups.jl", "value() = 1", "value() = 2") == ["shared"]
    @test selected_names(root, "test/setups.jl", "other() = 1", "other() = 2") == String[]
    @test selected_names(root, "test/setups.jl", "other() = 1", "other(x::Absent) = 1") == ["shared"]
    @test selected_names(root, "test/setups.jl", "using Test", "import Test") == ["shared"]
    @test selected_names(root, "test/setups.jl", "READY = true", "READY = false") == ["shared"]
    @test selected_names(root, "test/setups.jl", "module Shared", "module Renamed") == ["shared"]
    @test selected_names(root, "test/setups.jl", "module Shared", "module Shared # note") == String[]
    @test selected_names(root, "test/setups.jl", "field::Int", "field::Absent") == ["shared"]
    @test selected_names(root, "test/setups.jl", "lent() = 1", "lent() = 2") == ["lent"]
    @test selected_names(root, "test/setups.jl", "snippet = 1", "snippet = 2") == ["snippet"]

    # Two items on one line are two items.
    pair = "@testitem \"first\" begin; 1; end; @testitem \"second\" begin; 2; end\n"
    delta = Fallout.items_delta("t.jl", Fallout.source_items(pair, "t.jl"), Fallout.source_items(replace(pair, "2" => "3"), "t.jl"), [Fallout.Hunk(1, 1, 1, 1, [chomp(pair)], [chomp(replace(pair, "2" => "3"))])])
    @test [item.name for item in delta.new_hit] == ["first", "second"]

    write_file(root, "test/new_tests.jl", "@testitem \"new\" begin\nend\n")
    map = read_map(joinpath(root, "map.toml"))
    @test names_in(select_testsets(root, map, map.commit, "")) == ["new"]
    rm(joinpath(root, "test/new_tests.jl"))

    # `__init__` runs before every test, on disk as in memory.
    loading = selected_after(root, "src/P.jl", "__init__() = nothing", "__init__() = println()")
    @test names_in(loading) == every
    @test any(occursin("`__init__`", reason) for reason in loading.full)
    selector = Fallout.EditSelector(root; map = "map.toml", build = false)
    source = read(joinpath(root, "src/P.jl"), String)
    changed = replace(source, "__init__() = nothing" => "__init__() = println()")
    @test names_in(Fallout.select_edit(selector, "src/P.jl", changed)) == every
    guarded = replace(source, "__init__() = nothing" => "@static if true\n    __init__() = nothing\nend")
    @test names_in(Fallout.select_edit(selector, "src/P.jl", guarded)) == every
    # The edit replaces the file, so one that restores it leaves nothing changed.
    write_file(root, "src/P.jl", changed)
    restored = Fallout.EditSelector(root; map = "map.toml", build = false)
    @test names_in(Fallout.select_edit(restored, "src/P.jl", changed)) == every
    @test isempty(names_in(Fallout.select_edit(restored, "src/P.jl", source)))
end

@testset "a covered script's includes reach the testsets that run its functions" begin
    root = mktempdir()
    test_item_fixture(root)
    # A runner can load a helper that no test names.
    write_file(root, "scripts/helper.jl", "include(\"limits.jl\")\ninclude(\"reader.jl\")\nrun_case() = LIMIT\n")
    write_file(root, "scripts/limits.jl", "const LIMIT = 1\n")
    write_file(root, "scripts/reader.jl", "ENV[\"FALLOUT_LIMIT\"] = 1\nunread() = read(\"data/unread.csv\")\nparsed() = read(\"data/sample.jl\")\n")
    write_file(root, "data/sample.jl", "sample() = 1\n")
    git_run(root, "add", "-A")
    git_run(root, "commit", "-q", "-m", "helper")
    commit = strip(git_run(root, "rev-parse", "HEAD"))
    with_helper = replace(
        read(joinpath(root, "map.toml"), String), r"commit = \"\w+\"" => "commit = \"$commit\"",
        "sources = [\"src\"]" => "sources = [\"src\"]\nscripts = [\"scripts/helper.jl\", \"scripts/reader.jl\"]",
        "[definitions]\n" => "[definitions]\n\"scripts/helper.jl\" = [\"run_case()\"]\n\"scripts/reader.jl\" = [\"unread()\", \"parsed()\"]\n",
        "functions = { \"src/P.jl\" = \"1\" }" => "functions = { \"src/P.jl\" = \"1\", \"scripts/helper.jl\" = \"1\" }",
        "functions = { \"src/P.jl\" = \"2\" }" => "functions = { \"src/P.jl\" = \"2\", \"scripts/reader.jl\" = \"1\" }",
    )
    write_file(root, "map.toml", with_helper)
    @test selected_names(root, "scripts/limits.jl", "LIMIT = 1", "LIMIT = 2") == ["f"]
    # The testsets that run `unread` read the data. The include of its file does not.
    @test selected_names(root, "data/unread.csv", "1", "2") == ["rows"]
    @test selected_names(root, "scripts/reader.jl", "read(", "readlines(") == ["rows"]
    # A script that names a changed `.jl` file can include it, so its includers count. Its own load is as before.
    @test selected_names(root, "data/sample.jl", "sample() = 1", "sample() = 2") == ["f"]
    # No map tells who reads the effect of a statement that defines nothing.
    @test selected_names(root, "scripts/reader.jl", "= 1", "= 2") == ["f", "rows"]
    @test selected_names(root, "scripts/helper.jl", "include(\"limits.jl\")", "include(\"inner.jl\")") == ["f"]
end

@testset "a changed body in a covered script selects the testsets that run it, and no other user of a setup that includes it" begin
    root = mktempdir()
    test_item_fixture(root)
    write_file(root, "scripts/steps.jl", "first_step() = 1\nsecond_step() = 2\nconst LIMIT = 3\nread_rows() = read(\"data/unread.csv\")\nENV[\"FALLOUT_LIMIT\"] = 1\n")
    write_file(root, "scripts/all_steps.jl", "include(\"steps.jl\")\nlast_step() = 4\n")
    write_file(root, "test/step_setups.jl", "@testsetup module Steps\ninclude(\"../scripts/all_steps.jl\")\nend\n@testsetup module Text\nconst TEXT = read(\"../scripts/steps.jl\", String)\nend\n")
    write_file(root, "test/step_tests.jl", "@testitem \"first\" setup = [Steps] begin\n    Steps.first_step()\nend\n@testitem \"second\" setup = [Steps] begin\n    Steps.second_step()\nend\n@testitem \"text\" setup = [Text] begin\n    Text.TEXT\nend\n")
    git_run(root, "add", "-A")
    git_run(root, "commit", "-q", "-m", "steps")
    commit = strip(git_run(root, "rev-parse", "HEAD"))
    entry(name::AbstractString, functions::AbstractString)::String = "[testsets.$name]\nstatus = \"ok\"\nms = 1\nfunctions = { $functions }\n"
    map_text = replace(
        read(joinpath(root, "map.toml"), String), r"commit = \"\w+\"" => "commit = \"$commit\"",
        "sources = [\"src\"]" => "sources = [\"src\"]\nscripts = [\"scripts/all_steps.jl\", \"scripts/steps.jl\"]",
        "[definitions]\n" => "[definitions]\n\"scripts/steps.jl\" = [\"first_step()\", \"second_step()\", \"read_rows()\"]\n\"scripts/all_steps.jl\" = [\"last_step()\"]\n",
    )
    write_file(root, "map.toml", map_text * entry("first", "\"scripts/steps.jl\" = \"1\"") * entry("second", "\"scripts/steps.jl\" = \"2\"") * entry("text", ""))
    steps, users = "scripts/steps.jl", ["first", "second", "text"]
    @test selected_names(root, steps, "first_step() = 1", "first_step() = 2") == ["first", "text"]
    @test selected_names(root, steps, "first_step() = 1", "first_step() = 1 # note") == ["text"]
    @test selected_names(root, "scripts/all_steps.jl", "last_step() = 4", "last_step() = 5") == String[]
    # Each of these can change how the script loads, and a setup that fails to load fails all its users.
    for (before, after) in ("first_step()" => "first_step(x::Absent = 1)", "const LIMIT = 3" => "const LIMIT = Absent", "ENV[\"FALLOUT_LIMIT\"] = 1" => "ENV[\"FALLOUT_LIMIT\"] = 2")
        @test selected_names(root, steps, before, after) == users
    end
    @test selected_names(root, "scripts/all_steps.jl", "include(\"steps.jl\")", "include(\"inner.jl\")") == ["first", "second"]
    # The map knows who runs `read_rows`, but a statement of the script could read the data too.
    @test selected_names(root, "data/unread.csv", "1", "2") == users
    # A map without the scripts cannot tell who runs them.
    write_file(root, "map.toml", replace(read(joinpath(root, "map.toml"), String), r"scripts = .*\n" => ""))
    @test selected_names(root, steps, "first_step() = 1", "first_step() = 2") == users
end

@testset "a file with the name of one that the package includes is another file" begin
    root = mktempdir()
    test_item_fixture(root)
    write_file(root, "src/P.jl", replace(read(joinpath(root, "src/P.jl"), String), "__init__() = nothing" => "__init__() = nothing\ninclude(\"inner.jl\")"))
    write_file(root, "src/inner.jl", "own() = 1\n")
    git_run(root, "add", "-A")
    git_run(root, "commit", "-q", "-m", "own")
    commit = strip(git_run(root, "rev-parse", "HEAD"))
    write_file(root, "map.toml", replace(read(joinpath(root, "map.toml"), String), r"commit = \"\w+\"" => "commit = \"$commit\""))
    @test selected_names(root, "scripts/inner.jl", "inner() = 1", "inner() = 2") == ["package script", "script"]

    # A package that defines its own `include`, or an alias of that name, can load the file from anywhere.
    plain = read(joinpath(root, "src/P.jl"), String)
    for own in ("include(path::String) = Base.include(P, joinpath(\"../scripts\", path))", "const include = load_from_scripts")
        write_file(root, "src/P.jl", replace(plain, "f(x) = x + 1" => "$own\nf(x) = x + 1"))
        git_run(root, "commit", "-qam", "own include")
        commit = strip(git_run(root, "rev-parse", "HEAD"))
        write_file(root, "map.toml", replace(read(joinpath(root, "map.toml"), String), r"commit = \"\w+\"" => "commit = \"$commit\""))
        @test length(selected_names(root, "scripts/inner.jl", "inner() = 1", "inner() = 2")) == 9
    end

    # An include that no covered source answers can load any file of its name.
    located(text::AbstractString)::Fallout.Located = Fallout.Located("src/P.jl", only(Fallout.source_items(text, "src/P.jl")))
    paths = Set(["src/P.jl", "src/inner.jl"])
    @test isempty(Fallout.without_includes(located("include(\"inner.jl\")"), paths))
    for text in ("include(\"absent.jl\")", "include(\"\$folder/inner.jl\")", "Base.include(P, \"inner.jl\")", "include(joinpath(folder, \"inner.jl\"))")
        @test Fallout.without_includes(located(text), paths) == text
    end
end

@testset "a changed file selects the tests whose code names it" begin
    root = mktempdir()
    test_item_fixture(root)

    @test selected_names(root, "data/rows.csv", "1", "2") == ["rows"]
    @test selected_names(root, "data/labels.csv", "a", "b") == ["labels"]
    @test selected_names(root, "data/unread.csv", "1", "2") == String[]
    @test selected_names(root, "scripts/outer.jl", "include", "Base.include") == ["package script", "script"]
    # The test names `outer.jl`, which names `inner.jl`.
    @test selected_names(root, "scripts/inner.jl", "inner() = 1", "inner() = 2") == ["package script", "script"]
    @test selected_names(root, "scripts/inner.jl", "inner() = 1", "inner() = 1 # note") == ["package script", "script"]

    # A file that does not parse is data to the test that reads it.
    @test selected_names(root, "test/syntax.jl", "f( = 1", "f( = 2") == ["syntax"]
    # The package loads what its sources include.
    write_file(root, "src/P.jl", read(joinpath(root, "src/P.jl"), String) * "Base.include(@__MODULE__, \"../scripts/loaded.jl\")\n")
    write_file(root, "scripts/loaded.jl", "loaded() = 1\n")
    git_run(root, "add", "-A")
    git_run(root, "commit", "-q", "-m", "loaded")
    commit = strip(git_run(root, "rev-parse", "HEAD"))
    map_text = read(joinpath(root, "map.toml"), String)
    write_file(root, "map.toml", replace(map_text, r"commit = \"\w+\"" => "commit = \"$commit\""))
    @test length(selected_names(root, "scripts/loaded.jl", "loaded() = 1", "loaded() = 2")) == 9

    # A map that covers the scripts still tells the package's includes from a script's.
    covering_scripts = replace(read(joinpath(root, "map.toml"), String), "sources = [\"src\"]" => "sources = [\"src\"]\nscripts = [\"scripts/inner.jl\", \"scripts/loaded.jl\", \"scripts/outer.jl\"]")
    write_file(root, "map.toml", covering_scripts)
    @test selected_names(root, "scripts/inner.jl", "inner() = 1", "inner() = 2") == ["package script", "script"]
    @test length(selected_names(root, "scripts/loaded.jl", "loaded() = 1", "loaded() = 2")) == 9

    # A build or a refresh sees the same files.
    layout, sources = read_map(joinpath(root, "map.toml")).layout, ["src"]
    @test isempty(Fallout.code_changes(root, commit, layout, "tools/run", sources, "."))
    write_file(root, "data/unread.csv", "2\n")
    @test isempty(Fallout.code_changes(root, commit, layout, "tools/run", sources, "."))
    write_file(root, "data/rows.csv", "2\n")
    @test Fallout.code_changes(root, commit, layout, "tools/run", sources, ".") == ["data/rows.csv"]
    @test_throws "differs from commit" Fallout.require_committed(root, commit, layout, "tools/run", sources, ".")
    git_run(root, "checkout", "-q", "data")
    write_file(root, "tools/run", "")
    @test Fallout.code_changes(root, commit, layout, "tools/run", sources, ".") == ["tools/run"]
    rm(joinpath(root, "tools/run"))
    for tests in (".", "src", "src/test")
        overlapping = Fallout.Layout(:items, tests, "", "")
        @test_throws "overlaps a source directory" Fallout.require_committed(root, commit, overlapping, "tools/run", sources, ".")
    end
    # A script keeps every changed file it leads to, however deep.
    write_file(root, "scripts/outer.jl", "include(\"inner.jl\")\nread(\"data/rows.csv\")\n")
    write_file(root, "scripts/inner.jl", "read(\"data/unread.csv\")\n")
    origins = Fallout.naming_files(Fallout.Snapshot(root, ""), sources, ["data/rows.csv", "data/unread.csv"])
    @test origins["scripts/outer.jl"] == Set(["data/rows.csv", "data/unread.csv"])
    git_run(root, "checkout", "-q", "scripts")
    git_run(root, "config", "grep.patternType", "absent")
    @test_throws "git grep failed" Fallout.naming_files(Fallout.Snapshot(root, ""), sources, ["data/rows.csv"])
    git_run(root, "config", "--unset", "grep.patternType")

    # Between two commits, the names are read from the later one.
    before = read_map(joinpath(root, "map.toml"))
    write_file(root, "scripts/inner.jl", "inner() = 2\n")
    git_run(root, "commit", "-q", "-am", "inner")
    @test names_in(select_testsets(root, before, before.commit, "HEAD")) == ["package script", "script"]
end

@testset "a test that runs a script which analyzes code is static analysis" begin
    for analysis in ("names(P; all = true)", "readdir(joinpath(pkgdir(P), \"src\"))")
        root = mktempdir()
        test_item_fixture(root)
        write_file(root, "scripts/inner.jl", analysis * "\n")
        write_file(
            root, "test/helper_tests.jl", """
            @testsetup module Runs
            run_script() = include("../scripts/outer.jl")
            inspect(::Int) = include("../scripts/outer.jl")
            inspect(::String) = 1
            end
            @testitem "helper" setup = [Runs] begin
                Runs.run_script()
            end
            @testitem "overload" setup = [Runs] begin
                Runs.inspect("")
            end
            @testitem "source script" begin
                include("../src/check_api.jl")
            end
            """
        )
        write_file(root, "src/check_api.jl", analysis * "\n")
        git_run(root, "add", "-A")
        git_run(root, "commit", "-q", "-m", "analysis")
        commit = strip(git_run(root, "rev-parse", "HEAD"))
        entry = join("[testsets.\"$name\"]\nstatus = \"ok\"\nms = 1\nfunctions = { \"src/P.jl\" = \"\" }\n" for name in ("helper", "overload", "source script"))
        write_file(root, "map.toml", replace(read(joinpath(root, "map.toml"), String), r"commit = \"\w+\"" => "commit = \"$commit\"") * entry)
        @test Fallout.analysis_files(Fallout.Snapshot(root, ""), ["src"]) == ["scripts/inner.jl", "scripts/outer.jl", "src/check_api.jl", "test/helper_tests.jl", "test/sub/b_tests.jl"]
        selection = selected_after(root, "src/P.jl", "labels() = LABELS", "labels() = LABELS\nconst HIDDEN = 1")
        @test names_in(selection) == ["helper", "package script", "script", "source script"]
        @test all(==(Fallout.STATIC_ANALYSIS_REASON), last.(selection.reasons))
        @test selected_names(root, "data/unread.csv", "1", "2") == String[]
    end
end

@testset "a file's name in code is matched with its folder" begin
    names_file = Fallout.names_file
    @test names_file("read(\"data/a.csv\")", "data/a.csv")
    @test names_file("joinpath(root, \"data\", \"a.csv\")", "data/a.csv")
    @test names_file("read(\"../data/a.csv\")", "data/a.csv")
    @test names_file("read(\"./a.csv\")", "data/a.csv")
    @test names_file("read(\"\$folder/a.csv\")", "data/a.csv")
    @test names_file("read(\"\$(folder())/a.csv\")", "data/a.csv")
    @test names_file("read(\"a.csv\")", "a.csv")
    @test names_file("read(\"/home/me/a.csv\")", "a.csv")
    @test names_file("read(\"../here/a.csv\")", "a.csv")
    @test !names_file("read(\"archive/a.csv\")", "a.csv")
    @test !names_file("read(\"archive/a.csv\")", "data/a.csv")
    @test !names_file("read(\"data.csv\")", "data/a.csv")
    @test names_file("read(\"/home/data/a.csv\")", "data/a.csv")
    @test names_file("read(\"my data/a.csv\")", "my data/a.csv")
    @test !names_file("read(\"archive/nested/a.csv\")", "data/nested/a.csv")
    @test !names_file("read(\"data/a.csv.bak\")", "data/a.csv")
    @test !names_file("read(\"aa.csv\")", "data/a.csv")
    # A variable's name is not its text.
    @test !names_file("read(\"\$a.csv\")", "data/a.csv")
    @test !names_file("println(\"threads \$threads data \$data\")", "data/a.csv")
    @test !names_file("println(\"\$data/\$name\")", "data/a.csv")
    @test names_file("read(\"\$folder/data/\$name\")", "data/a.csv")
end

@testset "code names a data file by a folder that it can read whole" begin
    named(text) = Fallout.names_file(text, "test/fixtures/fields/one/part.arrow")
    @test named("readdir(joinpath(@__DIR__, \"fixtures\", \"fields\"))")
    @test named("const ROOT = \"fixtures/fields/\"")
    @test named("read(\"fixtures/fields/\$hash/part-\$number.arrow\")")
    @test named("joinpath(dirname(dirname(home(1))), \"fixtures\", name)")
    @test named("for folder in (\"fixtures\", \"scripts\") end")
    @test named("joinpath(ROOT, \"fields/one\")")
    @test !named("include(joinpath(@__DIR__, \"fixtures\", \"game.jl\"))")
    @test !named("joinpath(dirname(dirname(home(1))), \"fixtures\", \"game.jl\")")
    @test !named("read(\"fixtures/game.arrow\")")
    @test !named("read(\"other/fields\")")
    @test !named("fields = 1")
    # Only a scan reads a `.jl` file by its folder, and static analysis covers scans.
    @test !Fallout.names_file("joinpath(@__DIR__, \"fixtures\")", "test/fixtures/game.jl")
end

@testset "a changed file beside the tests selects its readers" begin
    root = mktempdir()
    test_item_fixture(root)
    write_file(root, "test/fixtures/fields/one.arrow", "1\n")
    write_file(root, "test/unnamed.csv", "1\n")
    write_file(
        root, "test/data_tests.jl", """
        @testsetup module Fields
        const FIELDS = joinpath(@__DIR__, "fixtures", "fields")
        load() = read(joinpath(FIELDS, string("one", ".arrow")))
        end
        @testitem "fields" setup = [Fields] begin
            Fields.load()
        end
        @testitem "scan" begin
            readdir(@__DIR__)
        end
        """
    )
    git_run(root, "add", "-A")
    git_run(root, "commit", "-q", "-m", "fields")
    commit = strip(git_run(root, "rev-parse", "HEAD"))
    entries = join("[testsets.\"$name\"]\nstatus = \"ok\"\nms = 1\nfunctions = { \"src/P.jl\" = \"\" }\n" for name in ("fields", "scan"))
    write_file(root, "map.toml", replace(read(joinpath(root, "map.toml"), String), r"commit = \"\w+\"" => "commit = \"$commit\"") * entries)
    @test issubset(["fields", "scan"], selected_names(root, "test/fixtures/fields/one.arrow", "1", "2"))
    @test isdisjoint(["f", "rows", "labels"], selected_names(root, "test/fixtures/fields/one.arrow", "1", "2"))
    # Nobody can tell who reads a file that no code names.
    unnamed = selected_after(root, "test/unnamed.csv", "1", "2")
    @test issubset(["f", "rows", "labels", "fields", "scan"], names_in(unnamed))
    @test unnamed.full == ["test/unnamed.csv changed: no code names this file beside the tests"]
end

@testset "a tracked file that an exclude rule matches still names files" begin
    root = mktempdir()
    test_item_fixture(root)
    write_file(root, "test/untracked.jl", "read(\"data/unread.csv\")\n")
    holding(text) = Fallout.files_holding(Fallout.Snapshot(root, ""), [text])
    @test holding("unread.csv") == ["test/untracked.jl"]
    before = selected_names(root, "data/rows.csv", "1", "2"), selected_names(root, "scripts/inner.jl", "inner() = 1", "inner() = 2")
    write_file(root, ".git/info/exclude", "*\n")
    @test isempty(holding("unread.csv")) && holding("inner.jl") == ["scripts/outer.jl"]
    @test (selected_names(root, "data/rows.csv", "1", "2"), selected_names(root, "scripts/inner.jl", "inner() = 1", "inner() = 2")) == before
end

@testset "a revision's files come from one read, and each text is parsed once" begin
    root = mktempdir()
    test_item_fixture(root)
    write_file(root, "src/empty.jl", "")
    git_run(root, "add", "-A")
    git_run(root, "commit", "-q", "-m", "empty")
    snapshot = Fallout.Snapshot(root, "HEAD")
    for path in ("src/P.jl", "src/empty.jl", "test/syntax.jl", "data/rows.csv")
        @test Fallout.read_file(snapshot, path) == read(joinpath(root, path), String)
    end
    @test_throws ProcessFailedException Fallout.read_file(snapshot, "src/absent.jl")
    items = Fallout.source_items("parsed_once() = 1\n", "a.jl")
    empty!(items)
    @test only(Fallout.source_items("parsed_once() = 1\n", "b.jl")).name == "parsed_once"
end

"A runner that matches a regex against the bare names of the test items, as ReTestItems does."
const ITEM_RUNNER = """
using Test, P
const PATTERN = Regex(only(ARGS))
items(part) = Meta.isexpr(part, (:toplevel, :block, :module)) ? reduce(vcat, map(items, part.args); init = []) : [part]
for file in ("a_tests.jl", "sub/b_tests.jl"), item in items(Meta.parseall(read(joinpath(@__DIR__, file), String)))
    Meta.isexpr(item, :macrocall) && occursin(PATTERN, item.args[3]) || continue
    println("ran ", item.args[3])
    Core.eval(Main, last(item.args))
end
"""

@testset "a directory of test items is built and run by bare names" begin
    root = mktempdir()
    git_run(root, "init", "-q")
    write_file(root, "Project.toml", "name = \"P\"\nuuid = \"f0000000-0000-4000-8000-000000000002\"\n")
    write_file(root, "src/P.jl", PACKAGE)
    write_file(root, "test/runtests.jl", ITEM_RUNNER)
    write_file(root, "test/a_tests.jl", "begin\nmodule Nested\n@testitem \"f\" begin\n    @test P.f(1) == 2\nend\nend\nend\n")
    write_file(root, "test/sub/b_tests.jl", "@testitem \"f and \\\\Export\" begin\n    @test P.g(P.f(1)) == 4\nend\n")
    git_run(root, "add", "-A")
    git_run(root, "commit", "-q", "-m", "base")
    Fallout.main(["build", "--root", root, "--tests", "test", "--map", "map.toml", "--jobs", "2"])
    map = read_map(joinpath(root, "map.toml"))
    @test map.layout.kind == :items
    @test map.testsets["f"].functions == Dict("src/P.jl" => Set(["f(x)"]))
    @test map.testsets["f and \\Export"].functions == Dict("src/P.jl" => Set(["f(x)", "g(x::Int)"]))
    static_options = Fallout.StaticMap.parse_options(["--root", root, "--tests", "test", "--commit", map.commit])
    @test_throws "needs a test entry file" Fallout.StaticMap.layout(static_options)
    write_file(root, "src/P.jl", replace(PACKAGE, "return 2x" => "return x + x"))
    chosen = printed(["run", "--root", root, "--map", "map.toml"])
    @test occursin("ran f and \\Export", chosen)
    @test !occursin("ran f\n", chosen)
end

@testset "environment files of the package and the runner's project select the full suite" begin
    dependency_file = Fallout.dependency_file
    @test dependency_file("Project.toml", ["src"], ".")
    @test dependency_file("Manifest-v1.12.toml", ["src"], ".")
    @test dependency_file("pkg/Project.toml", ["pkg/src"], ".")
    @test dependency_file("pkg/test/Project.toml", ["pkg/src"], "pkg/test")
    @test !dependency_file("pkg/docs/Project.toml", ["pkg/src"], "pkg/test")
    @test !dependency_file("pkg/test/Project.toml", ["pkg/src"], ".")
    @test !dependency_file("pkg/src/data.toml", ["pkg/src"], ".")
end

@testset "a caller that compares the packages itself still runs the tests that name a dependency file" begin
    root = mktempdir()
    fixture(root)
    # The runner installs the environment, and one test reads its file.
    write_file(root, "test/retest.jl", "isfile(\"Project.toml\")\n")
    write_file(root, "test/runtests.jl", replace(TESTS, "@test helper() == 1" => "@test !occursin(\"Q\", read(\"Project.toml\", String))"))
    git_run(root, "add", "-A")
    git_run(root, "commit", "-q", "-m", "name the project file")
    map = Fallout.read_map(joinpath(root, "map.toml"))
    write_file(root, "Project.toml", "name = \"P\"\n[deps]\nQ = \"11111111-2222-3333-4444-555555555555\"\n")
    @test !isempty(Fallout.select_testsets(root, map, "HEAD", "").full)
    chosen = Fallout.select_testsets(root, map, "HEAD", ""; dependency_files = false)
    @test isempty(chosen.full) && names_in(chosen) == ["helper user"]
    # The edits beside it select as usual.
    write_file(root, "src/P.jl", replace(PACKAGE, "x + 1" => "x + 2"))
    @test names_in(Fallout.select_testsets(root, map, "HEAD", ""; dependency_files = false)) == ["helper user", "runs f"]
    # The runner can read a table that names no package, such as a tolerance.
    for tolerance in ("1", "1.0")
        write_file(root, "Project.toml", "name = \"P\"\n[tests]\ntolerance = $tolerance\n")
        @test Fallout.select_testsets(root, map, "HEAD", ""; dependency_files = false).full == ["Project.toml changed: the runner names it"]
        git_run(root, "commit", "-qam", "tolerance $tolerance")
    end
end

@testset "path options take the form git reports paths in" begin
    path_option = Fallout.path_option
    @test path_option("./test/") == "test"
    @test path_option("./test/runtests.jl") == "test/runtests.jl"
    @test path_option(".") == "."
    @test path_option("pkg/../test") == "test"
end

"Each top-level item of `text` as `kind name key,key`."
function described(text::AbstractString)::Vector{String}
    return [
        string(item.kind, " ", item.name, " ", join(item.keys, ','))
            for item in Fallout.source_items(text, "q.jl")
    ]
end

@testset "the parser names every kind of top-level item" begin
    @test described("x ⊕ y = x + y") == ["function ⊕ ⊕"]
    @test described("(s::S)(y) = y") == ["function S S"]
    @test described("(::S{T})(y) where {T} = y") == ["function S S"]
    @test described("f(x)::Int = 1") == ["function f f"]
    @test described("const a, (b, c) = 1, (2, 3)") == ["binding  a,b,c"]
    @test described("data = [1]") == ["binding  data"]
    @test described("A.field = 1") == ["binding  "]
    @test described("macro twice(x)\n    :(2 * \$x)\nend") == ["binding twice twice"]
    @test described("@inline @noinline f(x) = x") == ["function f f"]
    @test described("@marker") == ["other  "]
    @test described("42") == ["other  "]
    @test described("@time @testset \"timed\" begin end") == ["testset timed timed"]
    @test described("@testset NAME begin end") == ["testset  "]
    @test isempty(described("# only a comment\n"))
    for spelled in ("getfield(M, :TOL)", "M.TOL", "var\"TOL\"", "getglobal(M, Symbol(\"TOL\"))")
        @test "TOL" in only(Fallout.source_items("f() = $spelled", "q.jl")).mentions
    end
    for built in ("Symbol(prefix, \"TOL\")", "Symbol(\"TO\" * \"L\")", "\"TOL\"")
        @test !("TOL" in only(Fallout.source_items("f() = $built", "q.jl")).mentions)
    end
    @test only(Fallout.source_items("module P\nmodule A\ng() = 1\nend\nend", "q.jl")).scope == "P.A"
    @test_throws "cannot parse q.jl" described("f(x = \n")

    items = Fallout.source_items(
        "struct S end\nconst V = Vector{S}\nconst W = V\nk(v::W) = 1\ninclude(\"a.jl\")",
        "q.jl",
    )
    located = [Fallout.Located("q.jl", item) for item in items if item.kind != :function]
    @test Fallout.name_closure(Set(["S"]), located) == Set(["S", "V", "W"])
    @test Fallout.binding_keys(last(items)) == String[]
    @test Fallout.binding_keys(only(item for item in items if item.kind == :function)) == ["k"]
    @test ranges_text(Int[]) == ""
    @test Fallout.path_class("test/data.csv", Set{String}(), "test", ["src"]) == :fixture
    @test Fallout.parse_file_change("a/n.jl b/n.jl\nnew file mode 100644\n").status == :added
    @test Fallout.parse_file_change("a/d.jl b/d.jl\ndeleted file mode 100644\n").status == :deleted
    old = joinpath(mktempdir(), "old.toml")
    write(old, "[meta]\ncommit = \"abc\"\n")
    @test_throws "rebuild it with `build`" read_map(old)
end

"""
A runner that runs the top-level testsets of the fixture's test files whose `/name`
matches the regex `ARGS[1]`, as ReTest does.
"""
const RUNNER = """
using Test
using P
const PATTERN = Regex(only(ARGS))
const FILES = ("runtests.jl", "slow.jl")
for expression in (part for file in FILES for part in Meta.parseall(read(joinpath(@__DIR__, file), String)).args)
    if Meta.isexpr(expression, :macrocall) && first(expression.args) == Symbol("@testset")
        _, _, name = expression.args
        if !occursin(PATTERN, "/" * name)
            continue
        end
    end
    Core.eval(Main, expression)
end
"""

@testset "build, merge, select and run a real repository" begin
    root = mktempdir()
    fixture(root)
    project = "name = \"P\"\nuuid = \"f0000000-0000-4000-8000-000000000001\"\n"
    write_file(root, "Project.toml", project)
    write_file(root, "test/retest.jl", RUNNER)
    tests = read(joinpath(root, "test/runtests.jl"), String)
    looped = "for round in 1:1\n    @testset \"looped\" begin end\nend\n"
    write_file(root, "test/runtests.jl", tests * looped)
    stubborn = "@testset \"stubborn\" begin\n    Base.exit_on_sigint(false)\n    try\n        sleep(600)\n    catch\n        sleep(600)\n    end\nend\n"
    write_file(root, "test/slow.jl", "@testset \"slow\" begin\n    sleep(600)\nend\n" * stubborn)
    write_file(root, "test/computed.jl", "using Test\n@testset \"\$(1 + 1)\" begin end\n")
    git_run(root, "add", "-A")
    git_run(root, "commit", "-q", "-m", "runner")
    common = ["--root", root, "--runner", "test/retest.jl", "--env", "FALLOUT_CHECK=1"]
    Fallout.main(["build", common..., "--map", "built.toml", "--jobs", "4", "--timeout", "60", "--only", "runs", "--only", "uses", "--only", "helper"])
    built = read_map(joinpath(root, "built.toml"))
    @test built.commit == strip(git_run(root, "rev-parse", "HEAD"))
    @test built.testsets["helper user"].status == "no-coverage"
    @test all(built.testsets[name].status == "ok" for name in ("runs f", "runs g", "uses S"))
    @test built.testsets["runs f"].functions == Dict("src/P.jl" => Set(["f(x)"]))
    @test built.testsets["uses S"].functions == Dict("src/P.jl" => Set(["h(s::S)"]))

    for shard in ("1/2", "2/2")
        Fallout.main(["build", common..., "--map", "shard-$(first(shard)).toml", "--shard", shard, "--jobs", "1", "--only", "r", "--only", "u", "--commit", built.commit])
    end
    Fallout.main(["merge", "--root", root, "--map", "merged.toml", "--in", "shard-1.toml", "--in", "shard-2.toml"])
    merged = read_map(joinpath(root, "merged.toml"))
    @test Dict(name => (testset.status, testset.functions) for (name, testset) in merged.testsets) ==
        Dict(name => (testset.status, testset.functions) for (name, testset) in built.testsets)
    @test_throws "more than one shard" Fallout.main(["merge", "--root", root, "--map", "twice.toml", "--in", "shard-1.toml", "--in", "shard-1.toml"])

    Fallout.main(["build", common..., "--map", "slow.toml", "--tests", "test/slow.jl", "--timeout", "1"])
    slow = read_map(joinpath(root, "slow.toml"))
    @test all(slow.testsets[name].status == "timeout" for name in ("slow", "stubborn"))
    @test_throws "no testset matches" Fallout.main(["build", common..., "--only", "absent"])
    @test_throws "computed name" Fallout.main(["build", common..., "--tests", "test/computed.jl"])

    write_file(root, "src/P.jl", replace(PACKAGE, "return 2x" => "return x + x"))
    @test_throws "differs from commit" Fallout.main(["build", common..., "--map", "dirty.toml"])
    selection = ["--root", root, "--map", "built.toml"]
    @test occursin("pattern: ", printed(["select", selection...]))
    @test occursin("runs g", printed(["run", selection...]))
    write_file(root, "Project.toml", project * "version = \"0.1.0\"\n")
    @test occursin("FULL SUITE: Project.toml", printed(["select", selection...]))
    @test_throws "is not a git checkout" Fallout.main(["select", "--root", joinpath(root, "src"), "--map", "../built.toml", "--base", "HEAD"])
    @test_throws "usage" Fallout.main(String[])
    @test_throws "needs a value" Fallout.main(["build", "--map"])
end

"A commit holding the working tree of `root`, untracked files included, made through a throwaway index."
function snapshot_commit(root::AbstractString)::String
    index = tempname()
    return try
        environment = ("GIT_INDEX_FILE" => index,)
        withenv(environment...) do
            git_run(root, "read-tree", "HEAD")
            git_run(root, "add", "-A")
            tree = strip(git_run(root, "write-tree"))
            return String(strip(git_run(root, "commit-tree", tree, "-p", "HEAD", "-m", "snapshot")))
        end
    finally
        rm(index; force = true)
    end
end

@testset "a base that holds an untracked file compares its text" begin
    root = mktempdir()
    fixture(root)
    write_file(root, "src/extra.jl", "extra(x) = x\n")
    write_file(root, "src/P.jl", replace(PACKAGE, "unused(x) = x" => "unused(x) = x\ninclude(\"extra.jl\")"))
    snapshot = snapshot_commit(root)
    map = read_map(joinpath(root, "map.toml"))
    # Unchanged since the snapshot: git calls the untracked file deleted, yet nothing changed.
    @test isempty(Fallout.file_changes(root, snapshot, ""))
    @test isempty(select_testsets(root, map, snapshot, "").reasons)
    write_file(root, "src/extra.jl", "extra(x) = x + 1\n")
    changes = Fallout.file_changes(root, snapshot, "")
    @test [(change.path, change.status) for change in changes] == [("src/extra.jl", :modified)]
    @test length(only(only(changes).hunks).added) == 1
end

@testset "affected testsets leave out the rules that fire for any change" begin
    selection = Fallout.Selection(
        [
            "a" => "runs changed `f` (src/P.jl:1-1)",
            "b" => Fallout.STATIC_ANALYSIS_REASON,
            "c" => Fallout.PARTIAL_COVERAGE_REASON * "timeout",
            "d" => Fallout.NEW_TESTSET_REASON,
            "b" => "edited testset (test/runtests.jl:3-5)",
        ],
        String[], String[], String[], 0, String[],
    )
    @test Fallout.affected_testsets(selection) == ["a", "b"]
    @test Fallout.testset_names(selection) == ["a", "b", "c", "d"]
end

@testset "refresh brings a coverage map up to the working tree" begin
    root = mktempdir()
    fixture(root)
    write_file(root, "Project.toml", "name = \"P\"\nuuid = \"f0000000-0000-4000-8000-000000000001\"\n")
    write_file(root, "test/retest.jl", RUNNER)
    write_file(root, "test/slow.jl", "")
    git_run(root, "add", "-A")
    git_run(root, "commit", "-q", "-m", "runner")
    Fallout.main(["build", "--root", root, "--runner", "test/retest.jl", "--map", "built.toml", "--jobs", "4"])
    before = read_map(joinpath(root, "built.toml"))
    @test before.testsets["runs g"].functions == Dict("src/P.jl" => Set(["g(x::Int)"]))

    # An uncommitted edit: g now calls f. The map does not know "runs g" runs f.
    write_file(root, "src/P.jl", replace(PACKAGE, "return 2x" => "return f(x) + x - 1"))
    snapshot = snapshot_commit(root)
    ran = Fallout.refresh_map(root, snapshot; map = "built.toml", jobs = 2)
    @test ran == ["runs g"]
    after = read_map(joinpath(root, "built.toml"))
    @test after.commit == snapshot
    @test after.testsets["runs g"].functions == Dict("src/P.jl" => Set(["f(x)", "g(x::Int)"]))
    @test after.testsets["runs f"].functions == before.testsets["runs f"].functions
    @test after.testsets["runs f"].ms == before.testsets["runs f"].ms
    @test after.testsets["uses S"].functions == before.testsets["uses S"].functions
    @test Set(keys(after.testsets)) == Set(keys(before.testsets))
    # The refreshed map selects "runs g" for a change to f, which the old one could not.
    write_file(root, "src/P.jl", replace(PACKAGE, "return 2x" => "return f(x) + x - 1", "x + 1" => "x + 2"))
    refreshed = select_testsets(root, after, after.commit, "")
    @test Fallout.affected_testsets(refreshed) == ["runs f", "runs g"]
    @test ("runs g" => "runs changed `f` (src/P.jl:6-6)") in refreshed.reasons
    write_file(root, "src/P.jl", replace(PACKAGE, "return 2x" => "return f(x) + x - 1"))
    # A snapshot of the same tree leaves the map alone.
    @test isempty(Fallout.refresh_map(root, snapshot_commit(root); map = "built.toml"))
    @test read_map(joinpath(root, "built.toml")).commit == snapshot
    # An ignored Manifest is in no commit, yet changes what the tests run against: every testset runs.
    write_file(root, ".git/info/exclude", "Manifest.toml\n")
    write_file(root, "Manifest.toml", "# an ignored environment\n")
    same = snapshot_commit(root)
    built_map = read_map(joinpath(root, "built.toml"))
    @test isempty(Fallout.code_changes(root, snapshot, built_map.layout, built_map.runner, built_map.sources, built_map.project))
    @test Fallout.refresh_map(root, same; map = "built.toml", jobs = 4) == sort(collect(keys(before.testsets)))
    @test isempty(Fallout.refresh_map(root, same; map = "built.toml"))
end

"""
Run the unit scenarios' `phase` in a child process. It tracks coverage of this package,
which holds `tree`, so the child's runs of Fallout count toward the package's coverage.
"""
function unit_phase(tree::AbstractString, phase::AbstractString)::Bool
    script = joinpath(@__DIR__, "units_scenarios.jl")
    command = `$(Base.julia_cmd()) --startup-file=no --project=$(Base.active_project()) --code-coverage=@$(pkgdir(Fallout)) $script $tree $phase`
    return success(pipeline(command; stdout, stderr))
end

@testset "units reuse results while the code they ran is unchanged" begin
    tree = mktempdir(pkgdir(Fallout))
    mkpath(joinpath(tree, "src"))
    @test unit_phase(tree, "coverage")
    @test unit_phase(tree, "reuse")
    uncovered = `$(Base.julia_cmd()) --startup-file=no --code-coverage=none --project=$(Base.active_project()) -e 'using Fallout; unit_cache()'`
    message = IOBuffer()
    @test !success(pipeline(uncovered; stderr = message))
    @test occursin("--code-coverage=@DIR", String(take!(message)))
    @test_throws "--code-coverage=@DIR" Fallout.tracked_root(0, "")
    @test_throws "--code-coverage=@DIR" Fallout.tracked_root(1, "")
    @test Fallout.tracked_root(1, tree) == tree
end

include("static_map.jl")
include("static_integration.jl")
include("compiled_map.jl")
