"""
    Fallout

Test impact analysis (regression test selection): run only the tests a change can affect.
Works for any Julia package whose testsets can be run by name through a runner script that
takes a regex (ReTest's convention), or whose test files are suites of their own that a
runner script runs by path (`--suites`).

  build   map testsets by coverage, or infer their reach with `--static`
  merge   join the maps of a sharded build
  select  compare the working tree (or `--to REV`) with a base and print the testsets
          whose executed code, or whose referenced definitions, changed
  run     select, then run the selected testsets through the runner

The selector never loads the package under test. Units (`unit`, `unit_cache`) run inside
a test process and cache results while the code they ran is unchanged. See README.md.
"""
module Fallout

using Dates: Dates
using SHA: SHA
using TOML: TOML
import Base.JuliaSyntax as JS
using Base.JuliaSyntax: @K_str

export main, unit, unit_cache, UnitCache
public EditSelector, select_edit, select_testsets, testset_names, affected_testsets, read_map,
    refresh_map, runner_arguments, retest_pattern, Selection, CoverageMap, CompiledMap

# ---------------------------------------------------------------------------------------
# Items: the top-level definitions of a Julia file
# ---------------------------------------------------------------------------------------

"""
One top-level item of a file. `kind` is `:function`, `:binding` (struct, abstract or
primitive type, const, global, assignment, macro), `:testset`, `:include` or `:other`.
`keys` are the names the item defines (empty for `:other`), `mentions` every identifier
inside it, `header` a function's signature without whitespace, `doc_first:doc_last`
the docstring's lines (`0:-1` for none), and `scope` the modules it lies in (`A.B`).
"""
struct Item
    kind::Symbol
    name::String
    keys::Vector{String}
    first::Int
    last::Int
    doc_first::Int
    doc_last::Int
    mentions::Set{String}
    includes::Vector{String}
    header::String
    scope::String
    text::String
end

"""
The first line that Julia can give a method of `item`: the docstring's, if it has one. Julia 1.14 gives that line to a
documented function behind a macro, such as `@noinline f(x) = x`.
"""
start_line(item::Item)::Int = item.doc_first > 0 ? item.doc_first : item.first

"Whether a method at `line` of the file is one of `item`."
holds_line(item::Item, line::Integer)::Bool = start_line(item) <= line <= item.last

"An item and the file it came from."
struct Located
    path::String
    item::Item
end

first_line(node::JS.SyntaxNode)::Int = JS.source_line(node)

function last_line(node::JS.SyntaxNode)::Int
    return first(JS.source_location(node.source, last(JS.byte_range(node))))
end

"""
Leaf kinds that name a macro in Julia 1.12's JuliaSyntax (`MacroName` holds `testset` for
`@testset`). Julia 1.13 parses a macro name as an `Identifier`, and lacks these kinds, so
they are compared by name.
"""
const MACRO_NAME_KINDS = ("MacroName", "StringMacroName", "CmdMacroName")

"""
    identifier_texts(node)

Every identifier and macro name below `node`, without the `@` of a macro.
"""
function identifier_texts(node::JS.SyntaxNode)::Vector{String}
    if JS.is_leaf(node)
        kind = JS.kind(node)
        if kind == K"Identifier" || string(kind) in MACRO_NAME_KINDS
            return [String(lstrip(JS.sourcetext(node), '@'))]
        end
        return String[]
    end
    parts = JS.children(node)
    inner = collect(String, Iterators.flatten((identifier_texts(part) for part in parts)))
    # `Symbol("TOL")` names `TOL` as `:TOL` does.
    if JS.kind(node) == K"call" && length(parts) == 2
        callee, argument = parts
        if String(JS.sourcetext(callee)) == "Symbol" && !isempty(literal_string(argument))
            return vcat(inner, literal_string(argument))
        end
    end
    return inner
end

"The value of a string literal with no interpolation; empty for anything else."
function literal_string(node::JS.SyntaxNode)::String
    if JS.kind(node) == K"string"
        parts = JS.children(node)
        if length(parts) == 1 && JS.kind(first(parts)) == K"String"
            return String(first(parts).val)
        end
    end
    return ""
end

"Literal paths of the `include(\"...\")` calls below `node`."
function include_paths(node::JS.SyntaxNode)::Vector{String}
    if JS.is_leaf(node)
        return String[]
    end
    parts = JS.children(node)
    if JS.kind(node) == K"call" &&
            length(parts) == 2 &&
            String(JS.sourcetext(first(parts))) == "include"
        path = literal_string(last(parts))
        if !isempty(path)
            return [path]
        end
    end
    return collect(String, Iterators.flatten((include_paths(part) for part in parts)))
end

"The name a function signature defines; a callable object's methods are known by its type."
function callee_name(node::JS.SyntaxNode)::String
    kind = JS.kind(node)
    parts = JS.children(node)
    if kind == K"call"
        if JS.is_prefix_call(node)
            return callee_name(first(parts))
        end
        _, operator = parts
        return String(JS.sourcetext(operator))
    end
    if kind in (K"where", K"curly")
        return callee_name(first(parts))
    end
    if kind == K"::"
        # `f(x)::T` annotates a return type; `(s::S)(x)` and `(::S)(x)` define methods of `S`.
        if JS.kind(first(parts)) == K"call"
            return callee_name(first(parts))
        end
        return callee_name(last(parts))
    end
    if kind == K"."
        # `Base.:(==)` and `Base.:+` define `==` and `+`, the names callers mention.
        return String(
            lstrip(
                chopsuffix(chopprefix(last(split(JS.sourcetext(node), '.')), ":("), ")"),
                ':',
            )
        )
    end
    return String(JS.sourcetext(node))
end

"The name of a `struct`, `abstract type` or `primitive type` header."
function type_name(node::JS.SyntaxNode)::String
    if JS.kind(node) in (K"<:", K"curly")
        return type_name(first(JS.children(node)))
    end
    return String(JS.sourcetext(node))
end

"The names an assignment or declaration target binds."
function binding_targets(node::JS.SyntaxNode)::Vector{String}
    kind = JS.kind(node)
    if kind == K"Identifier"
        return [String(JS.sourcetext(node))]
    end
    if kind in (K"::", K"=")
        return binding_targets(first(JS.children(node)))
    end
    if kind in (K"tuple", K"parens")
        return collect(String, Iterators.flatten((binding_targets(part) for part in JS.children(node))))
    end
    return String[]
end

"The definition a macro call wraps: the last argument, through nested macro calls."
function unwrap_macro(node::JS.SyntaxNode)::JS.SyntaxNode
    if JS.kind(node) == K"macrocall"
        parts = JS.children(node)
        if length(parts) > 1
            return unwrap_macro(last(parts))
        end
    end
    return node
end

"The macros whose calls are testsets: Test's, and the test items of TestItems."
const TESTSET_MACROS = ("testset", "testitem")

"The macros that define code test items share: `@testsetup module NAME`, `@testmodule NAME` and `@testsnippet NAME`."
const SETUP_MACROS = ("testsetup", "testmodule", "testsnippet")

"The name of the macro that `node` calls, without its `@`."
called_macro(node::JS.SyntaxNode)::String = String(lstrip(JS.sourcetext(first(JS.children(node))), '@'))

"Whether `node` is a call that defines a shared test setup."
setup_call(node::JS.SyntaxNode)::Bool = JS.kind(node) == K"macrocall" && called_macro(node) in SETUP_MACROS

"""
    setup_items(node, scope)

The items of the shared test setup that `node` defines. Each function in its body is an item of
its own, as at the top level of a test file. The rest runs for every test that names the setup,
so the setup's first line, types, assignments and calls define its name too.
"""
function setup_items(node::JS.SyntaxNode, scope::AbstractString)::Vector{Item}
    arguments = JS.children(node)[2:end]
    parts = JS.kind(first(arguments)) == K"module" ? JS.children(first(arguments)) : arguments
    name = String(JS.sourcetext(first(part for part in parts if JS.kind(part) == K"Identifier")))
    line = first_line(node)
    module_words = JS.kind(first(arguments)) == K"module" ? ("module ", " end") : ("", "")
    text = string("@", called_macro(node), " ", first(module_words), name, last(module_words))
    declaration = Item(:binding, name, [name], line, line, 0, -1, Set{String}(), String[], "", scope, text)
    within_setup = join(filter(!isempty, [scope, name]), '.')
    inner = collect(Item, Iterators.flatten((node_items(part, 0:-1, within_setup) for part in JS.children(last(parts)))))
    return vcat(declaration, [item.kind == :function ? item : also_defining(item, name) for item in inner])
end

"The `item` as a definition of `name` too, beside the names it binds."
also_defining(item::Item, name::AbstractString)::Item = Item(
    :binding, name, vcat(name, item.keys), item.first, item.last, item.doc_first, item.doc_last,
    item.mentions, item.includes, "", item.scope, item.text,
)

"The `@testset` and `@testitem` calls reachable from `node` through macro calls (`@changeprecision X @testset ...`)."
function testset_nodes(node::JS.SyntaxNode)::Vector{JS.SyntaxNode}
    if JS.kind(node) == K"macrocall"
        parts = JS.children(node)
        if called_macro(node) in TESTSET_MACROS
            return [node]
        end
        return collect(JS.SyntaxNode, Iterators.flatten((testset_nodes(part) for part in parts)))
    end
    return JS.SyntaxNode[]
end

"Whether `node` is a block (`begin … end`, statements on one line) or a module that holds testsets or shared test setups."
function groups_tests(node::JS.SyntaxNode)::Bool
    return JS.kind(node) in (K"block", K"toplevel", K"module") && !JS.is_leaf(node) &&
        any(part -> !isempty(testset_nodes(part)) || setup_call(part) || groups_tests(part), JS.children(node))
end

"A testset's literal name; empty when it is interpolated."
function testset_name(node::JS.SyntaxNode)::String
    names = String[
        literal_string(part)
            for part in JS.children(node)
            if JS.kind(part) == K"string"
    ]
    if isempty(names)
        return ""
    end
    return first(names)
end

"`(kind, name, keys, header)` of a definition node."
function describe_core(core::JS.SyntaxNode)::Tuple{Symbol, String, Vector{String}, String}
    if JS.is_leaf(core)
        return (:other, "", String[], "")
    end
    kind = JS.kind(core)
    parts = JS.children(core)
    if kind == K"function"
        signature = first(parts)
        name = callee_name(signature)
        return (:function, name, [name], replace(JS.sourcetext(signature), r"\s+" => ""))
    end
    if kind in (K"struct", K"abstract", K"primitive")
        name = type_name(first(parts))
        return (:binding, name, [name], "")
    end
    if kind == K"macro"
        name = callee_name(first(parts))
        return (:binding, name, [name], "")
    end
    if kind in (K"const", K"global", K"local")
        targets = collect(String, Iterators.flatten((binding_targets(part) for part in parts)))
        return (:binding, "", targets, "")
    end
    if kind == K"="
        return (:binding, "", binding_targets(first(parts)), "")
    end
    if kind == K"call" && String(JS.sourcetext(first(parts))) == "include"
        return (:include, "", String[], "")
    end
    return (:other, "", String[], "")
end

function build_item(
        whole::JS.SyntaxNode,
        description::Tuple{Symbol, String, Vector{String}, String},
        doc::UnitRange{Int},
        scope::AbstractString,
    )::Item
    kind, name, keys, header = description
    return Item(
        kind,
        name,
        keys,
        first_line(whole),
        last_line(whole),
        first(doc),
        last(doc),
        Set(identifier_texts(whole)),
        include_paths(whole),
        header,
        scope,
        String(JS.sourcetext(whole)),
    )
end

function node_items(
        node::JS.SyntaxNode,
        doc::UnitRange{Int},
        scope::AbstractString,
    )::Vector{Item}
    kind = JS.kind(node)
    if kind == K"module"
        parts = JS.children(node)
        # Julia 1.14 puts a syntax `VERSION` node before the name.
        name = only(part for part in parts if JS.kind(part) == K"Identifier")
        inner = join(filter(!isempty, [scope, String(JS.sourcetext(name))]), '.')
        return collect(Item, Iterators.flatten((node_items(part, 0:-1, inner) for part in JS.children(last(parts)))))
    end
    if kind == K"doc"
        parts = JS.children(node)
        return node_items(
            last(parts),
            first_line(first(parts)):last_line(first(parts)),
            scope,
        )
    end
    found = testset_nodes(node)
    if !isempty(found)
        name = testset_name(first(found))
        return [build_item(node, (:testset, name, [name], ""), doc, scope)]
    end
    if setup_call(node)
        return setup_items(node, scope)
    end
    if groups_tests(node)
        return collect(Item, Iterators.flatten((node_items(part, 0:-1, scope) for part in JS.children(node))))
    end
    if kind == K"macrocall"
        return [build_item(node, describe_core(unwrap_macro(node)), doc, scope)]
    end
    return [build_item(node, describe_core(node), doc, scope)]
end

"The syntax tree of a file, or the parser's error."
function parsed(text::AbstractString, label::AbstractString)::Union{JS.SyntaxNode, JS.ParseError}
    stream = JS.ParseStream(text)
    JS.parse!(stream; rule = :all)
    if JS.any_error(stream)
        return JS.ParseError(stream; filename = label)
    end
    return JS.build_tree(JS.SyntaxNode, stream; filename = label)
end

"What a text holds: its top-level items, `nothing` if it does not parse, and whether it defines test items (`holds_test_items`)."
const Contents = @NamedTuple{items::Union{Nothing, Vector{Item}}, tests::Bool}

"The contents of each text that this process has read. A process that selects again reads mostly the same files."
const KNOWN_CONTENTS = Dict{String, Contents}()
const CONTENTS_LOCK = ReentrantLock()

"The number of texts at which `KNOWN_CONTENTS` starts again, so that a long process does not collect every version of every file."
const CONTENTS_LIMIT = 4096

"The contents of `text`, read once in a process."
function contents(text::AbstractString)::Contents
    known = @lock CONTENTS_LOCK get(KNOWN_CONTENTS, text, nothing)
    if known !== nothing
        return known
    end
    tree = parsed(text, "")
    found = (; items = tree isa JS.ParseError ? nothing : tree_items(tree), tests = holds_test_items(text))
    return @lock CONTENTS_LOCK begin
        length(KNOWN_CONTENTS) < CONTENTS_LIMIT || empty!(KNOWN_CONTENTS)
        KNOWN_CONTENTS[String(text)] = found
    end
end

"""
    source_items(text, label)

The top-level items of a file (modules are entered; their own line is not an item). A file that does not parse is an
error that names `label` and carries the parser's message.
"""
function source_items(text::AbstractString, label::AbstractString)::Vector{Item}
    (; items) = contents(text)
    if items === nothing
        error("cannot parse ", label, ":\n", sprint(showerror, parsed(text, label)::JS.ParseError))
    end
    return copy(items)
end

"The top-level items of a file's syntax tree."
tree_items(tree::JS.SyntaxNode)::Vector{Item} = collect(Item, Iterators.flatten((node_items(part, 0:-1, "") for part in JS.children(tree))))

# ---------------------------------------------------------------------------------------
# Git
# ---------------------------------------------------------------------------------------

function git(root::AbstractString, args::AbstractString...)::String
    return read(`git -C $root -c core.quotepath=off --no-pager $(collect(args))`, String)
end

"""
A tree to read files from: revision `revision` of the repository, or the working tree when empty.
`texts` holds the `.jl` files of a revision by path, once a read asked for one.
"""
struct Snapshot
    root::String
    revision::String
    texts::Dict{String, String}
end
Snapshot(root::AbstractString, revision::AbstractString)::Snapshot = Snapshot(String(root), String(revision), Dict{String, String}())

function read_file(snapshot::Snapshot, path::AbstractString)::String
    if isempty(snapshot.revision)
        return read(joinpath(snapshot.root, path), String)
    end
    if endswith(path, ".jl") && isempty(snapshot.texts)
        merge!(snapshot.texts, julia_texts(snapshot.root, snapshot.revision))
    end
    return get(snapshot.texts, path) do
        git(snapshot.root, "show", string(snapshot.revision, ":", path))
    end
end

"The text of each `.jl` file at `revision`, by path. One Git process reads them all."
function julia_texts(root::AbstractString, revision::AbstractString)::Dict{String, String}
    blobs = filter(endswith(".jl") ∘ first, tree_blobs(root, revision))
    paths = collect(keys(blobs))
    output = IOBuffer(read(pipeline(`git -C $root cat-file --batch`; stdin = IOBuffer(join((blobs[path] for path in paths), '\n') * "\n"))))
    return Dict(
        map(paths) do path
            size = parse(Int, last(split(readline(output), ' ')))
            content = String(read(output, size))
            read(output, Char)
            path => content
        end
    )
end

function label(snapshot::Snapshot, path::AbstractString)::String
    if isempty(snapshot.revision)
        return String(path)
    end
    return string(first(snapshot.revision, 10), ":", path)
end

"""
    slashed(path)

`path` with the platform's separator replaced by `/`, the separator of map keys, git paths
and test paths. `normpath`, `relpath` and coverage tracefiles use the platform's (`\\` on
Windows); where that is already `/` this changes nothing.
"""
slashed(path::AbstractString)::String = replace(path, Base.Filesystem.path_separator => "/")

"""
    within(path, dir)

Whether `path` lies in directory `dir`, both relative to the root and `/`-separated. The root
itself is `.` or, as the folder of a file in it, empty.
"""
within(path::AbstractString, dir::AbstractString)::Bool = dir in ("", ".") || startswith(path, string(dir, "/"))

"A path option in the form git reports paths: normalized, `/`-separated, no trailing `/` (`./test/` is `test`)."
path_option(path::AbstractString)::String = String(rstrip(slashed(normpath(path)), '/'))

"The items of `path` at `snapshot`, followed by the items of each file it includes, recursively."
function located_items(snapshot::Snapshot, path::AbstractString)::Vector{Located}
    items = source_items(read_file(snapshot, path), label(snapshot, path))
    return collect(Located, Iterators.flatten((included_items(snapshot, path, item) for item in items)))
end

function included_items(snapshot::Snapshot, path::AbstractString, item::Item)::Vector{
        Located,
    }
    nested = (
        located_items(snapshot, slashed(normpath(joinpath(dirname(path), file))))
            for file in item.includes
    )
    return vcat([Located(String(path), item)], collect(Located, Iterators.flatten(nested)))
end

"""
Default `--suite-pattern`: a file under the suites directory is a suite when its name starts
with `test_`.
"""
const DEFAULT_SUITE_PATTERN = raw"^test_.*\.jl$"

"""
    suite_paths(snapshot, dir, pattern)

The files under `dir` whose name matches `pattern`, as `/`-separated paths from the root: the
tracked files at a revision, every file in the working tree.
"""
function suite_paths(
        snapshot::Snapshot,
        dir::AbstractString,
        pattern::AbstractString,
    )::Vector{String}
    if isempty(snapshot.revision)
        found = [
            replace(relpath(joinpath(folder, file), snapshot.root), '\\' => '/')
                for (folder, _, files) in walkdir(joinpath(snapshot.root, dir))
                for file in files
        ]
    else
        found = collect(keys(tree_blobs(snapshot.root, snapshot.revision)))
    end
    return sort(
        [
            path
                for path in found
                if within(path, dir) && occursin(Regex(pattern), basename(path))
        ]
    )
end

"""
    suite_items(snapshot, dir, pattern)

One `:testset` item per suite file under `dir`, named by its path from `dir` and spanning the
whole file, followed by the items of the files it includes, recursively.
"""
function suite_items(
        snapshot::Snapshot,
        dir::AbstractString,
        pattern::AbstractString,
    )::Vector{Located}
    return collect(
        Located, Iterators.flatten(
            (
                suite_file_items(snapshot, dir, path)
                    for path in suite_paths(snapshot, dir, pattern)
            )
        )
    )
end

"""
The suite of file `path`, followed by the items of the files it includes. A testset in an
included file runs as part of the suite, so it adds its mentions to the suite instead of being
a testset of its own.
"""
function suite_file_items(
        snapshot::Snapshot,
        dir::AbstractString,
        path::AbstractString,
    )::Vector{Located}
    text = read_file(snapshot, path)
    items = source_items(text, label(snapshot, path))
    includes = unique(collect(String, Iterators.flatten((item.includes for item in items))))
    nested = collect(
        Located, Iterators.flatten(
            (
                located_items(snapshot, slashed(normpath(joinpath(dirname(path), file))))
                    for file in includes
            )
        )
    )
    inner = [located.item for located in nested if located.item.kind == :testset]
    name = relpath_slash(path, dir)
    suite = Item(
        :testset,
        name,
        [name],
        1,
        max(1, count(==('\n'), text)),
        0,
        -1,
        reduce(union, (item.mentions for item in vcat(items, inner)); init = Set{String}()),
        includes,
        "",
        "",
        text,
    )
    return vcat(
        [Located(String(path), suite)],
        [located for located in nested if located.item.kind != :testset],
    )
end

"Each suite's name, with the files it runs: its own and those it includes, recursively."
function suite_files(
        snapshot::Snapshot,
        dir::AbstractString,
        pattern::AbstractString,
    )::Dict{String, Set{String}}
    return Dict(
        relpath_slash(path, dir) => Set(
            located.path
                for located in suite_file_items(snapshot, dir, path)
        )
            for path in suite_paths(snapshot, dir, pattern)
    )
end

"`path` relative to directory `dir`, both `/`-separated paths from the root."
relpath_slash(path::AbstractString, dir::AbstractString)::String = String(
    chopprefix(
        path,
        string(dir, "/"),
    )
)

"""
Where a suite's testsets are, by `kind`:

  * `:entry`: the `@testset`s of the entry file `tests` and of the files it includes
  * `:items`: the `@testitem`s in the `.jl` files of the directory `tests`
  * `:suites`: the files of the directory `suites` whose name matches `suite_pattern`, each a testset
"""
struct Layout
    kind::Symbol
    tests::String
    suites::String
    suite_pattern::String
end

"The layout that the options of a build in `root` describe."
function Layout(
        root::AbstractString;
        tests::AbstractString,
        suites::AbstractString,
        suite_pattern::AbstractString,
    )::Layout
    if !isempty(suites)
        return Layout(:suites, tests, suites, suite_pattern)
    end
    return Layout(isdir(joinpath(root, tests)) ? :items : :entry, tests, suites, suite_pattern)
end

"The layout that a map's `meta` records. Maps from before `layout` have an entry file or suites."
function Layout(meta::AbstractDict)::Layout
    suites = get(meta, "suites", "")
    kind = get(meta, "layout", isempty(suites) ? "entry" : "suites")
    return Layout(Symbol(kind), meta["tests"], suites, get(meta, "suite_pattern", DEFAULT_SUITE_PATTERN))
end

"The entries of a map's `meta` that `Layout(meta)` reads."
layout_meta(layout::Layout)::Dict{String, Any} = Dict{String, Any}(
    "layout" => String(layout.kind), "tests" => layout.tests,
    "suites" => layout.suites, "suite_pattern" => layout.suite_pattern,
)

"The directory that holds the tests."
function tests_directory(layout::Layout)::String
    if layout.kind == :suites
        return layout.suites
    end
    return layout.kind == :items ? layout.tests : dirname(layout.tests)
end

"Whether `text` calls a macro that defines a test item or a shared test setup, outside comments and strings."
function holds_test_items(text::AbstractString)::Bool
    names = ("testitem", SETUP_MACROS...)
    if !any(name -> occursin(string("@", name), text), names)
        return false
    end
    # A string or a comment is one token, so an `@` token is a macro call's.
    words = [JS.untokenize(token, text) for token in JS.tokenize(text)]
    return any(((sign, word),) -> sign == "@" && word in names, zip(words, Iterators.drop(words, 1)))
end

"The test items of a snapshot, laid out as `layout` says."
function test_items(snapshot::Snapshot, layout::Layout)::Vector{Located}
    if layout.kind == :suites
        return suite_items(snapshot, layout.suites, layout.suite_pattern)
    end
    if layout.kind == :entry
        return located_items(snapshot, layout.tests)
    end
    # Any other file of the directory (a script, a fixture that does not parse) is one its readers name.
    texts = [path => read_file(snapshot, path) for path in snapshot_source_files(snapshot, [layout.tests])]
    return Located[
        Located(path, item) for (path, text) in texts if contents(text).tests
            for item in source_items(text, label(snapshot, path))
    ]
end

struct Hunk
    old_first::Int
    old_count::Int
    new_first::Int
    new_count::Int
    removed::Vector{String}
    added::Vector{String}
end

struct FileChange
    path::String
    status::Symbol
    hunks::Vector{Hunk}
end

count_or_one(text::AbstractString)::Int = isempty(text) ? 1 : parse(Int, text)

function parse_hunk(chunk::AbstractString)::Hunk
    lines = split(chunk, '\n')
    found = match(r"^-(\d+),*(\d*) \+(\d+),*(\d*) @@", first(lines))
    return Hunk(
        parse(Int, found[1]),
        count_or_one(found[2]),
        parse(Int, found[3]),
        count_or_one(found[4]),
        String[
            chopprefix(line, "-")
                for line in Iterators.drop(lines, 1)
                if startswith(line, "-")
        ],
        String[
            chopprefix(line, "+")
                for line in Iterators.drop(lines, 1)
                if startswith(line, "+")
        ]
    )
end

function parse_file_change(chunk::AbstractString)::FileChange
    pieces = split(chunk, r"^@@ "m)
    header = first(pieces)
    found = match(r"^a/(.+) b/(.+)\n", header)
    status = :modified
    if occursin(r"^new file mode"m, header)
        status = :added
    end
    if occursin(r"^deleted file mode"m, header)
        status = :deleted
    end
    hunks = [parse_hunk(piece) for piece in Iterators.drop(pieces, 1)]
    return FileChange(String(found[2]), status, hunks)
end

parse_diff(text::AbstractString)::Vector{FileChange} = [
    parse_file_change(chunk)
        for chunk in split(text, r"^diff --git "m; keepempty = false)
]

"A file git does not track yet, as a change that adds all its lines."
function untracked_change(root::AbstractString, path::AbstractString)::FileChange
    if endswith(path, ".jl")
        lines = readlines(joinpath(root, path))
        return FileChange(
            String(path),
            :added,
            [Hunk(0, 0, 1, length(lines), String[], lines)],
        )
    end
    return FileChange(String(path), :added, Hunk[])
end

"The flags of every diff the selector reads: the hunks of a change come from git, one way, and
a source file holding a NUL byte is still diffed as text."
const DIFF_FLAGS = ("--text", "--no-renames", "--no-color", "--no-ext-diff", "-U0")

"""
    file_changes(root, base, target)

The files that differ between revision `base` and `target` (the working tree, untracked
files included, when `target` is empty), without rename detection: a rename is a deletion
and an addition.
"""
function file_changes(
        root::AbstractString,
        base::AbstractString,
        target::AbstractString,
    )::Vector{FileChange}
    revisions = filter(!isempty, [String(base), String(target)])
    tracked = parse_diff(git(root, "diff", DIFF_FLAGS..., revisions..., "--"))
    if !isempty(target)
        return tracked
    end
    listing = git(root, "ls-files", "--others", "--exclude-standard")
    paths = split(listing, '\n'; keepempty = false)
    if isempty(paths)
        return tracked
    end
    # A base can hold a file the index does not track (a commit of the whole working tree, or a
    # file untracked since): git reports it deleted, but it is on disk, so compare the two texts.
    held = Set(keys(tree_blobs(root, base)))
    kept = [change for change in tracked if !(change.status == :deleted && change.path in held && change.path in paths)]
    untracked = FileChange[]
    for path in paths
        if !(path in held)
            push!(untracked, untracked_change(root, path))
            continue
        end
        old = git(root, "show", string(base, ":", path))
        new = read(joinpath(root, path), String)
        if old != new
            hunks = endswith(path, ".jl") ? text_hunks(root, old, new) : Hunk[]
            push!(untracked, FileChange(String(path), :modified, hunks))
        end
    end
    return vcat(kept, untracked)
end

"Blob hash of every file at `revision`, as `git ls-tree` reports it."
function tree_blobs(root::AbstractString, revision::AbstractString)::Dict{String, String}
    listing = git(root, "ls-tree", "-r", "--full-tree", revision)
    rows = [
        split(row, r"[ \t]"; limit = 4)
            for row in split(listing, '\n'; keepempty = false)
    ]
    return Dict(String(row[4]) => String(row[3]) for row in rows)
end

"The `.jl` files under the `sources` directories at `revision`."
function source_files(
        root::AbstractString,
        revision::AbstractString,
        sources::AbstractVector{<:AbstractString},
    )::Vector{String}
    return sort(
        [
            path
                for path in keys(tree_blobs(root, revision))
                if endswith(path, ".jl") &&
                any(within(path, dir) for dir in sources)
        ]
    )
end

# ---------------------------------------------------------------------------------------
# Coverage map
# ---------------------------------------------------------------------------------------

"""
One testset's coverage: its status, wall time, and for each source file the signature
headers of the functions it executed (a function counts as run when any of its lines,
signature to `end`, ran). `names` are the names of the statements that wrote a method it ran,
when no function in the source holds that method; only a map of compiled code has them.
"""
struct TestsetCoverage
    status::String
    ms::Int
    functions::Dict{String, Set{String}}
    names::Set{String}
end

"""
A coverage map. `definitions` lists each source file's function headers at `commit`, in
file order, and a testset's coverage names functions by their position in that list.
`project` is the Julia project the runner runs in, relative to the root.
`layout` says where the testsets are. A
function is known by its file and its signature header without whitespace, so methods
sharing a name are told apart by their arguments, and an edit elsewhere in the file
leaves the identity alone.
`sources` are the source directories. `scripts` are the files outside them that the map covers
too: the scripts and test helpers that a run loaded (`CompiledMap.build`).
"""
struct CoverageMap
    commit::String
    layout::Layout
    sources::Vector{String}
    scripts::Vector{String}
    runner::String
    project::String
    definitions::Dict{String, Vector{String}}
    testsets::Dict{String, TestsetCoverage}
end

"Sorted line numbers as `1-5,9,12-30`."
function ranges_text(lines::AbstractVector{<:Integer})::String
    sorted = sort(unique(lines))
    if isempty(sorted)
        return ""
    end
    run_stops = vcat(findall(!=(1), diff(sorted)), length(sorted))
    run_starts = vcat(1, run_stops[1:(end - 1)] .+ 1)
    return join(
        (
            run_text(sorted[run_start], sorted[run_stop])
                for (run_start, run_stop) in zip(run_starts, run_stops)
        ),
        ',',
    )
end

function run_text(low::Integer, high::Integer)::String
    if low == high
        return string(low)
    end
    return string(low, '-', high)
end

function parse_ranges(text::AbstractString)::Vector{UnitRange{Int}}
    bounds = [split(token, '-') for token in split(text, ','; keepempty = false)]
    return [parse(Int, first(pair)):parse(Int, last(pair)) for pair in bounds]
end

"The entries at `positions` (as `ranges_text` writes them) of a list in the map: a file's function headers, or its `names`."
function headers_at(headers::AbstractVector{<:AbstractString}, positions::AbstractString)::Set{String}
    return Set(headers[position] for range in parse_ranges(positions) for position in range)
end

function read_map(path::AbstractString)::CoverageMap
    document = TOML.parsefile(path)
    if !haskey(document, "definitions")
        error(
            path,
            " is a line map from before definition identities; rebuild it with `build`",
        )
    end
    meta = document["meta"]
    definitions = Dict(
        String(file) => String[headers...]
            for (file, headers) in document["definitions"]
    )
    names = String[get(document, "names", String[])...]
    testsets = Dict(
        String(name) => TestsetCoverage(
            entry["status"],
            entry["ms"],
            Dict(
                String(file) => headers_at(definitions[file], positions)
                    for (file, positions) in entry["functions"]
            ),
            headers_at(names, get(entry, "names", "")),
        )
            for (name, entry) in document["testsets"]
    )
    # Maps from before `--project` ran the runner in the root's project.
    project = get(meta, "project", ".")
    return CoverageMap(
        meta["commit"],
        Layout(meta),
        String[meta["sources"]...],
        String[get(meta, "scripts", String[])...],
        meta["runner"],
        project,
        definitions,
        testsets,
    )
end

"""
    mapped_file(map, path, item)

The file whose map definitions hold function `item`'s header: `path` itself, else the
one other file defining that header (the function moved since the map was built). Empty
when the map has no such function: it was added, renamed or re-signed since the map was
built, or its header is defined in several other files.
"""
function mapped_file(map::CoverageMap, path::AbstractString, item::Item)::String
    if item.header in get(map.definitions, path, String[])
        return String(path)
    end
    holders = [file for (file, headers) in map.definitions if item.header in headers]
    if length(holders) == 1
        return only(holders)
    end
    return ""
end

"Names of the map's testsets that executed function `item`."
function covering(map::CoverageMap, path::AbstractString, item::Item)::Vector{String}
    file = mapped_file(map, path, item)
    return sort(
        [
            name
                for (name, entry) in map.testsets
                if item.header in get(entry.functions, file, Set{String}())
        ]
    )
end

"Names of the map's testsets that executed a function of the file `path`."
function running(map::CoverageMap, path::AbstractString)::Vector{String}
    return sort!([name for (name, entry) in map.testsets if !isempty(get(entry.functions, path, Set{String}()))])
end

# ---------------------------------------------------------------------------------------
# Selection
# ---------------------------------------------------------------------------------------

"""
Names whose use marks code that reads source files or analyzes the whole package (JET,
Aqua, file scans): such a testset depends on every source file, not on the lines it runs.
"""
const STATIC_MARKERS = Set(
    [
        "walkdir",
        "readdir",
        "pkgdir",
        "pathof",
        "Aqua",
        "test_opt",
        "test_call",
        "test_package",
        "report_opt",
        "report_call",
        "report_package",
    ]
)

"""
An `include` of one file by its literal path in a package. The map holds what the file's
functions run, and the item names the file, so this `pkgdir` or `pathof` is no scan.
"""
const NAMED_INCLUDE = r"\binclude\(\s*joinpath\((?:\s*dirname\()*\s*(?:pkgdir|pathof)\([^()]*\)[\s)]*(?:,\s*\"[^\"$]*\"\s*)+,?\s*\)\s*\)"

"A call that lists a module's names, the private ones included."
const LISTED_NAMES = r"\bnames\([^()]*all\s*=\s*true"

"Whether `item` reads or analyzes code: a marker name, or listing a module's names (`names(mod; all = true)`)."
function static_item(item::Item)::Bool
    located = ("pkgdir", "pathof")
    return any(marker -> marker in STATIC_MARKERS && !(marker in located), item.mentions) ||
        !isdisjoint(item.mentions, located) && occursin(r"\b(?:pkgdir|pathof)\b", replace(item.text, NAMED_INCLUDE => "")) ||
        occursin(LISTED_NAMES, item.text)
end

"""
The result of a selection: `reasons` pairs a testset name with the rule that selected it,
`full` lists why the whole suite must run, `uncovered` the changed functions no testset
executed, `notes` everything else the reader should know, `changed` how many functions
the change touched (added ones included) and `lacking` those of them the map does not know.
"""
struct Selection
    reasons::Vector{Pair{String, String}}
    full::Vector{String}
    uncovered::Vector{String}
    notes::Vector{String}
    changed::Int
    lacking::Vector{String}
end

"The hunks' touched old items and new items."
struct Delta
    path::String
    old_hit::Vector{Item}
    new_hit::Vector{Item}
end

"The functions a delta adds: touched new functions whose header no touched old function has."
function added_functions(delta::Delta)::Vector{Located}
    old_headers = Set(item.header for item in delta.old_hit if item.kind == :function)
    return [
        Located(delta.path, item)
            for item in delta.new_hit
            if item.kind == :function && !(item.header in old_headers)
    ]
end

function in_doc(items::AbstractVector{Item}, number::Integer)::Bool
    return any(item.doc_first <= number <= item.doc_last for item in items)
end

function ignorable_line(
        text::AbstractString,
        number::Integer,
        items::AbstractVector{Item},
    )::Bool
    stripped = strip(text)
    return isempty(stripped) || startswith(stripped, "#") || in_doc(items, number)
end

"The source tokens of `lines`, without whitespace and comments."
function code_tokens(lines::AbstractVector{<:AbstractString})::Vector{String}
    text = join(lines, '\n')
    return [
        String(JS.untokenize(token, text))
            for token in JS.tokenize(text)
            if !JS.is_whitespace(JS.kind(token))
    ]
end

"`expression` without line numbers, which move when code above it changes."
function unlined(expression::Expr)::Expr
    return Expr(
        expression.head,
        (unlined(part) for part in expression.args if !(part isa LineNumberNode))...
    )
end
function unlined(part::T)::T where {T}
    return part
end

"""
The digest of an item's code: its modules and its parsed expression. Comments, docstrings
and blanks do not count; a blank that changes the code (`[1 -x]`, `[1 - x]`) does.
"""
function code_digest(item::Item)::String
    expression = unlined(JS.parseall(Expr, item.text))
    return bytes2hex(SHA.sha1(string(item.scope, '\0', expression)))
end

"""
Whether a hunk changes nothing but blanks, comments and docstrings: the lines outside
docstrings carry the same tokens, and the items around the hunk parse the same.
"""
function ignorable(
        hunk::Hunk,
        old_items::AbstractVector{Item},
        new_items::AbstractVector{Item},
    )::Bool
    removed = [
        text
            for (offset, text) in enumerate(hunk.removed)
            if !ignorable_line(text, hunk.old_first + offset - 1, old_items)
    ]
    added = [
        text
            for (offset, text) in enumerate(hunk.added)
            if !ignorable_line(text, hunk.new_first + offset - 1, new_items)
    ]
    return code_tokens(removed) == code_tokens(added) &&
        code_digest.(items_around(old_items, hunk.old_first, hunk.old_count)) ==
        code_digest.(items_around(new_items, hunk.new_first, hunk.new_count))
end

function overlapping(items::AbstractVector{Item}, low::Integer, high::Integer)::Vector{Item}
    return [item for item in items if item.first <= high && item.last >= low]
end

"Items `count` lines from `start` touch; no lines touch the item they land inside."
function items_around(items::AbstractVector{Item}, start::Integer, count::Integer)::Vector{
        Item,
    }
    if count > 0
        return overlapping(items, start, start + count - 1)
    end
    return [item for item in items if item.first <= start && start < item.last]
end

"Old items a hunk touches; an insertion touches the item it lands inside."
function items_hit_old(items::AbstractVector{Item}, hunk::Hunk)::Vector{Item}
    return items_around(items, hunk.old_first, hunk.old_count)
end

function items_hit_new(items::AbstractVector{Item}, hunk::Hunk)::Vector{Item}
    if hunk.new_count > 0
        return overlapping(items, hunk.new_first, hunk.new_first + hunk.new_count - 1)
    end
    return Item[]
end

function items_at(snapshot::Snapshot, path::AbstractString, present::Bool)::Vector{Item}
    if !present
        return Item[]
    end
    return source_items(read_file(snapshot, path), label(snapshot, path))
end

"""
    file_delta(old_snapshot, new_snapshot, change)

Parse the file on both sides and keep the items touched by hunks that change more than
blanks, comments and docstrings. A file that does not parse raises an error.
"""
function file_delta(
        old_snapshot::Snapshot,
        new_snapshot::Snapshot,
        change::FileChange,
    )::Delta
    old_items = items_at(old_snapshot, change.path, change.status != :added)
    new_items = items_at(new_snapshot, change.path, change.status != :deleted)
    return items_delta(change.path, old_items, new_items, change.hunks)
end

"""
    items_delta(path, old_items, new_items, hunks)

The delta of file `path` whose items are `old_items` before and `new_items` after `hunks`:
the items touched by the hunks that change more than blanks, comments and docstrings.
"""
function items_delta(
        path::AbstractString,
        old_items::AbstractVector{Item},
        new_items::AbstractVector{Item},
        hunks::AbstractVector{Hunk},
    )::Delta
    hunks = [hunk for hunk in hunks if !ignorable(hunk, old_items, new_items)]
    # Two items can share a line, so each counts by itself (`Item`s compare by identity).
    old_hit = unique(collect(Item, Iterators.flatten((items_hit_old(old_items, hunk) for hunk in hunks))))
    new_hit = unique(collect(Item, Iterators.flatten((items_hit_new(new_items, hunk) for hunk in hunks))))
    return Delta(String(path), old_hit, new_hit)
end

function headers(items::AbstractVector{Item}, name::AbstractString)::Vector{String}
    return sort([item.header for item in items if item.name == name])
end

"Function names whose set of signatures differs between the old and new touched items."
function widened_names(delta::Delta)::Vector{String}
    old_functions = [item for item in delta.old_hit if item.kind == :function]
    new_functions = [item for item in delta.new_hit if item.kind == :function]
    names = unique(
        vcat(
            [item.name for item in old_functions],
            [item.name for item in new_functions],
        )
    )
    return [
        name
            for name in names
            if headers(old_functions, name) != headers(new_functions, name)
    ]
end

"The modules of the functions whose signatures a delta changes: a signature is evaluated as its module loads."
function signature_modules(delta::Delta)::Vector{String}
    names = widened_names(delta)
    return unique(
        [
            String(part)
                for item in vcat(delta.old_hit, delta.new_hit)
                if item.kind == :function && item.name in names
                for part in eachsplit(item.scope, '.'; keepempty = false)
        ]
    )
end

"The names a non-function item is known by; an item that defines none is known by what it mentions."
function binding_keys(item::Item)::Vector{String}
    if item.kind == :include
        return String[]
    end
    if item.kind == :function
        return [item.name]
    end
    if isempty(item.keys)
        return sort([name for name in item.mentions if !isdefined(Base, Symbol(name))])
    end
    return item.keys
end

"Whether `item` is a `using` or `import` statement."
import_item(item::Item)::Bool = item.kind == :other &&
    occursin(r"^\s*(using|import)\b", item.text)

"The names the `using` and `import` statements among `items` bring in."
function imported_names(items::AbstractVector{Item})::Vector{String}
    return unique(
        collect(String, Iterators.flatten((binding_keys(item) for item in items if import_item(item))))
    )
end

"""
The changed names of a delta: what its touched non-function items define, old and new. An
import defines nothing; it changes which names resolve. A name it stops importing breaks the
code that still mentions it, so it counts; a name it starts importing reaches only code that
starts using it, which is a change of its own.
"""
function delta_names(delta::Delta)::Vector{String}
    touched = [
        item
            for item in vcat(delta.old_hit, delta.new_hit)
            if item.kind in (:binding, :other) && !import_item(item)
    ]
    dropped = setdiff(imported_names(delta.old_hit), imported_names(delta.new_hit))
    return unique(
        vcat(
            collect(String, Iterators.flatten((binding_keys(item) for item in touched))),
            dropped,
        )
    )
end

"""
`seeds` plus every name defined by an item that mentions a name already in the set. Only
items that define names spread a change: a `using` line or a rule macro mentioning a
changed name defines nothing new.
"""
function name_closure(seeds::Set{String}, binders::AbstractVector{Located})::Set{String}
    grown = union(
        seeds,
        collect(
            String, Iterators.flatten(
                (
                    binder.item.keys
                        for binder in binders
                        if !isdisjoint(binder.item.mentions, seeds)
                )
            )
        ),
    )
    if length(grown) == length(seeds)
        return seeds
    end
    return name_closure(grown, binders)
end

"Whether `item` reads or analyzes code itself, mentions a name of `names`, or names a file of `scripts`."
function static_user(item::Item, names::AbstractSet{String}, scripts::AbstractVector{<:AbstractString})::Bool
    return static_item(item) || !isdisjoint(item.mentions, names) || any(file -> names_file(item.text, file), scripts)
end

"""
    static_closure(binders, scripts)

The names of the test definitions `binders` whose use reads or analyzes code, by themselves or
through the files `scripts`. Every definition of a name must do so, and Base's names stay out.
A struct whose constructor also reports a leak therefore stays out, as does a helper that
ordinary tests share.
"""
function static_closure(binders::AbstractVector{Located}, scripts::AbstractVector{<:AbstractString})::Set{String}
    ordinary = [binder.item for binder in binders if !static_user(binder.item, Set{String}(), scripts)]
    names, grown = Set{String}(), analysis_names(binders, ordinary)
    while grown != names
        names = grown
        filter!(item -> isdisjoint(item.mentions, names), ordinary)
        grown = analysis_names(binders, ordinary)
    end
    return names
end

"The names that `binders` define and no item of `ordinary` does, without Base's."
function analysis_names(binders::AbstractVector{Located}, ordinary::AbstractVector{Item})::Set{String}
    defined = Set{String}(name for binder in binders for name in binder.item.keys)
    taken = Set{String}(name for item in ordinary for name in item.keys)
    return filter!(name -> !isdefined(Base, Symbol(name)), setdiff!(defined, taken))
end

function describe_item(path::AbstractString, item::Item)::String
    return string(path, ":", item.first, "-", item.last)
end

"Testsets that run `item`, each paired with the rule that selected it."
function by_coverage(
        map::CoverageMap,
        path::AbstractString,
        item::Item,
        rule::AbstractString,
    )::Vector{Pair{String, String}}
    return [
        name => string(rule, " (", describe_item(path, item), ")")
            for name in covering(map, path, item)
    ]
end

function full_suite_reasons(
        changes::AbstractVector{FileChange},
        sources::AbstractVector{<:AbstractString},
        project::AbstractString,
    )::Vector{String}
    return [
        string(change.path, " changed")
            for change in changes
            if dependency_file(change.path, sources, project)
    ]
end

"""
    environment_digest(root, sources, project)

A digest of the environment files (`Project.toml`, `Manifest*.toml`) in the working tree of
`root` where they decide the environment (the folders `dependency_file` names, and `test`),
whether git tracks them or not: an ignored `Manifest.toml` changes what the tests run against
without changing any commit.
"""
function environment_digest(
        root::AbstractString,
        sources::AbstractVector{<:AbstractString},
        project::AbstractString,
    )::String
    folders = sort(unique(normpath.(vcat([".", String(project), "test"], [dirname(String(dir)) for dir in sources], String[sources...]))))
    context = SHA.SHA256_CTX()
    for folder in folders
        directory = joinpath(root, folder)
        isdir(directory) || continue
        for name in sort(readdir(directory))
            if name == "Project.toml" || (startswith(name, "Manifest") && endswith(name, ".toml"))
                SHA.update!(context, codeunits(string(folder, '/', name, '\0')))
                SHA.update!(context, read(joinpath(directory, name)))
                SHA.update!(context, codeunits("\0"))
            end
        end
    end
    return bytes2hex(SHA.digest!(context))
end

"""
    dependency_file(path, sources, project)

Whether `path` is a `Project.toml` or `Manifest*.toml` that decides the environment: in the
root, in or under a source directory, in the package holding a source directory (`pkg/` for
`pkg/src`), or in the runner's `project` directory.
"""
function dependency_file(
        path::AbstractString,
        sources::AbstractVector{<:AbstractString},
        project::AbstractString,
    )::Bool
    name = basename(path)
    named = name == "Project.toml" ||
        (startswith(name, "Manifest") && endswith(name, ".toml"))
    folders = Set(
        vcat(
            [""],
            [dirname(dir) for dir in sources],
            [project == "." ? "" : rstrip(project, '/')],
        )
    )
    placed = dirname(path) in folders ||
        any(within(path, dir) for dir in sources)
    return named && placed
end

"The tables of a `Project.toml` that choose the packages. A runner can read any other one as a setting of the suite."
const PACKAGE_TABLES = ("deps", "weakdeps", "extras", "sources", "compat", "extensions", "targets", "workspace")

"Whether the change of a dependency file touches only what it says about packages, which is all that a manifest says."
function only_packages(old_snapshot::Snapshot, new_snapshot::Snapshot, change::FileChange)::Bool
    basename(change.path) == "Project.toml" || return true
    "The other tables as text, since `1 == 1.0`."
    function settings(snapshot::Snapshot, present::Bool)::String
        tables = present ? TOML.parse(read_file(snapshot, change.path)) : Dict{String, Any}()
        return sprint((io, others) -> TOML.print(io, others; sorted = true), filter(!in(PACKAGE_TABLES) ∘ first, tables))
    end
    return settings(old_snapshot, change.status != :added) == settings(new_snapshot, change.status != :deleted)
end

function path_class(
        path::AbstractString,
        test_paths::AbstractSet{String},
        test_dir::AbstractString,
        sources::AbstractVector{<:AbstractString},
    )::Symbol
    if !endswith(path, ".jl")
        if within(path, test_dir)
            return :fixture
        end
        return :ignored
    end
    if path in test_paths
        return :test
    end
    if any(within(path, dir) for dir in sources)
        return :source
    end
    return :other
end

"""
    select_testsets(root, map, base, target; dependency_files = true)

Select the map's testsets affected by the change from revision `base` to `target` (the
working tree when `target` is empty).

With `dependency_files = false` a changed `Project.toml` or `Manifest.toml` does not run the full
suite. It still selects the tests that name the file. The caller compares the packages itself.

Rules, in the order they appear in the reasons:

  * full suite: a `Project.toml` or `Manifest.toml` changed, an `__init__`, or (unless the tests are an entry file) the runner
    or a file outside the sources that the runner names, other than a test file
  * runs changed code: the testset executed a line of a function whose body changed
  * dispatch: a function's signatures were added, removed or edited, so any testset that ran
    any method of that name may now dispatch differently
  * mentions changed definition: a struct, type, const, global, macro or other non-function
    item changed, and the testset executed a function that mentions its name (or a name
    defined by something that mentions it), or a method that a statement naming it wrote, or
    its own code mentions it
  * edited testset, new testset, changed test helper
  * names a changed file outside the sources (a fixture, a data file, a script): the testset, a
    helper it mentions, a script it names, or a function it executed holds the file's name
  * static analysis: the testset reads or analyzes code and any `.jl` file changed
"""
function select_testsets(
        root::AbstractString,
        map::CoverageMap,
        base::AbstractString,
        target::AbstractString;
        dependency_files::Bool = true,
    )::Selection
    set = change_set(root, map, base, target; dependency_files)
    if !isempty(set.full)
        return full_selection(set, set.full)
    end
    context = selection_context(map, set.old_snapshot, set.new_snapshot, set.new_tests; any_scanned = any(endswith(change.path, ".jl") || class == :fixture for (change, class) in zip(set.changes, set.classes)))
    return select_change_set(context, set)
end

"""
The change from one tree to another as a selection reads it. Each changed file has a class, and
a delta unless the change runs the full suite. `files` are the changed files outside the
sources, with the scripts that name them (`naming_files`), and `loose` those of them that code
leads to which no delta explains: a changed file itself, or what names a changed `.jl` file. `reloaded` are those of `files` whose
load the change can alter: all but the scripts of the map where only bodies of functions change (`only_bodies`), and what names
those alone. `full` lists the reasons to run the full suite.
"""
struct ChangeSet
    changes::Vector{FileChange}
    classes::Vector{Symbol}
    deltas::Vector{Union{Nothing, Delta}}
    old_snapshot::Snapshot
    new_snapshot::Snapshot
    new_tests::Vector{Located}
    files::Vector{String}
    loose::Vector{String}
    reloaded::Vector{String}
    full::Vector{String}
end


"""
    load_reasons(deltas)

Why the source deltas of a change run the full suite: `__init__` runs when the package loads,
before every testset. A block can define it too (`@static if`), so any other item that names it counts.
"""
function load_reasons(deltas::AbstractVector{Delta})::Vector{String}
    return unique(
        [
            string(delta.path, " changed `__init__`: it runs before every testset")
                for delta in deltas
                for item in vcat(delta.old_hit, delta.new_hit)
                if item.kind == :function ? item.name == "__init__" : "__init__" in item.mentions
        ]
    )
end

"Whether `delta` touches a top-level statement that defines no name, such as `ENV[\"LIMIT\"] = 1` or an `include`. No map tells who reads its effect."
has_effects(delta::Delta)::Bool =
    any(item -> item.kind == :include || item.kind in (:binding, :other) && !import_item(item) && isempty(item.keys), vcat(delta.old_hit, delta.new_hit))

"Whether `delta` changes the bodies of functions alone. The file then loads as before, except for the functions that it calls as it loads."
only_bodies(delta::Delta)::Bool = isempty(widened_names(delta)) && all(item -> item.kind == :function, vcat(delta.old_hit, delta.new_hit))

"The change set from revision `base` to `target` (the working tree when empty) under `map`. See `select_testsets` for `dependency_files`."
function change_set(
        root::AbstractString,
        map::CoverageMap,
        base::AbstractString,
        target::AbstractString;
        dependency_files::Bool = true,
    )::ChangeSet
    changes = file_changes(root, base, target)
    old_snapshot = Snapshot(String(root), String(base))
    new_snapshot = Snapshot(String(root), String(target))
    old_tests = test_items(old_snapshot, map.layout)
    new_tests = test_items(new_snapshot, map.layout)
    test_paths = Set(
        vcat(
            map.layout.kind == :entry ? [map.layout.tests] : String[],
            [located.path for located in vcat(old_tests, new_tests)],
        )
    )
    test_dir = tests_directory(map.layout)
    classes = [
        change.path in map.scripts ? :source : path_class(change.path, test_paths, test_dir, map.sources)
            for change in changes
    ]
    full = dependency_files ? full_suite_reasons(changes, map.sources, map.project) : String[]
    if map.layout.kind != :entry
        # The runner decides how every suite or test item runs. An entry file can be its own runner.
        append!(
            full,
            [
                string(change.path, " changed: the runner runs every testset")
                    for change in changes
                    if change.path == map.runner
            ],
        )
    end
    files, origins = String[], Dict{String, Set{String}}()
    if isempty(full)
        # A comment counts too: a test can read the file's text. So a script that the map covers stays here.
        outside = [change.path for (change, class) in zip(changes, classes) if class != :source || change.path in map.scripts]
        origins = naming_files(new_snapshot, map.sources, outside)
        files = collect(keys(origins))
        installed = dependency_files ? String[] :
            [change.path for change in changes if dependency_file(change.path, map.sources, map.project) && only_packages(old_snapshot, new_snapshot, change)]
        run_by = setdiff(outside, installed)
        beside = [change.path for (change, class) in zip(changes, classes) if class == :fixture && !dependency_file(change.path, map.sources, map.project)]
        append!(full, string.(filter(path -> !any(file -> names_file(read_file(new_snapshot, file), path), files_holding(new_snapshot, written_names([path]))), beside), " changed: no code names this file beside the tests"))
        append!(full, string.(runner_files(new_snapshot, map.runner, map.sources, test_paths, run_by), " changed: the runner names it"))
    end
    deltas = Union{Nothing, Delta}[
        isempty(full) && class in (:source, :test) ? file_delta(old_snapshot, new_snapshot, change) : nothing
            for (change, class) in zip(changes, classes)
    ]
    explained = Set(delta.path for delta in deltas if !isnothing(delta) && !has_effects(delta))
    loose = [file for (file, changed) in origins if any(path -> path == file || endswith(path, ".jl"), setdiff(changed, explained))]
    followed = Set(delta.path for delta in deltas if !isnothing(delta) && delta.path in map.scripts && only_bodies(delta))
    reloaded = [file for (file, changed) in origins if !issubset(changed, followed)]
    return ChangeSet(changes, classes, deltas, old_snapshot, new_snapshot, new_tests, files, loose, reloaded, full)
end

"The selection of a change set that runs the full suite: every runnable testset, for each of the reasons `full`."
function full_selection(set::ChangeSet, full::AbstractVector{<:AbstractString})::Selection
    runnable = Set(located.item.name for located in set.new_tests if located.item.kind == :testset)
    everything = [
        name => "full suite: " * reason
            for name in sort(collect(runnable))
            for reason in full
    ]
    return Selection(everything, full, String[], String[], 0, String[])
end

"""
    selection_context(map, old_snapshot, new_snapshot, new_tests; any_scanned)

The context of a selection from `old_snapshot` to `new_snapshot`, whose test items are
`new_tests`: the source items of the old tree, and each suite's files in the new one.
`any_scanned` tells whether a file changes that a scan can read, a `.jl` file or one beside the tests: only then does static analysis matter.
`select_testsets` and `EditSelector` both build theirs here.
"""
function selection_context(
        map::CoverageMap,
        old_snapshot::Snapshot,
        new_snapshot::Snapshot,
        new_tests::AbstractVector{Located};
        any_scanned::Bool,
    )::SelectionContext
    old_sources = collect(
        Located, Iterators.flatten(
            (
                [Located(path, item) for item in items_at(old_snapshot, path, true)]
                    for path in covered_files(old_snapshot, map.sources, map.scripts)
            )
        )
    )
    runnable = Set(located.item.name for located in new_tests if located.item.kind == :testset)
    suites = Dict{String, Set{String}}()
    if map.layout.kind == :suites
        suites = suite_files(new_snapshot, map.layout.suites, map.layout.suite_pattern)
    end
    analyzing = String[]
    if any_scanned
        analyzing = analysis_files(new_snapshot, map.sources)
    end
    return SelectionContext(map, old_sources, new_tests, suites, runnable, analyzing)
end

"""
    analysis_files(snapshot, sources)

The `.jl` files that analyze code, and those outside the directories `sources` that name one of
them. A test that names one is static analysis.
"""
function analysis_files(snapshot::Snapshot, sources::AbstractVector{<:AbstractString})::Vector{String}
    analyzing = String[]
    for path in files_holding(snapshot, vcat(collect(STATIC_MARKERS), "names("))
        (; items) = contents(read_file(snapshot, path))
        if items !== nothing && any(static_item, items)
            push!(analyzing, path)
        end
    end
    return sort!(collect(keys(naming_files(snapshot, sources, analyzing))))
end

"""
    snapshot_source_files(snapshot, sources)

The `.jl` files under the `sources` directories of a snapshot: those git tracks at its
revision, or for the working tree those it tracks or could (untracked, not ignored) and
that exist.
"""
function snapshot_source_files(
        snapshot::Snapshot,
        sources::AbstractVector{<:AbstractString},
    )::Vector{String}
    if !isempty(snapshot.revision)
        return source_files(snapshot.root, snapshot.revision, sources)
    end
    listing = git(snapshot.root, "ls-files", "--cached", "--others", "--exclude-standard", "--", sources...)
    return sort(
        unique(
            String(path)
                for path in split(listing, '\n'; keepempty = false)
                if endswith(path, ".jl") && isfile(joinpath(snapshot.root, path)) &&
                any(within(path, dir) for dir in sources)
        )
    )
end

"The `.jl` files of a snapshot that a map covers: those of its directories `sources`, and those of its `scripts` that exist there."
function covered_files(snapshot::Snapshot, sources::AbstractVector{<:AbstractString}, scripts::AbstractVector{<:AbstractString})::Vector{String}
    if isempty(scripts)
        return snapshot_source_files(snapshot, sources)
    end
    return filter(path -> path in scripts || any(dir -> within(path, dir), sources), snapshot_source_files(snapshot, ["."]))
end

"""
What a selection reads besides the change: the map, the source items of the old tree, the test
items of the new tree, each suite's files (with `suites`), and the testsets that can run.
`test_binders` and `static_names` follow from the test items.
"""
struct SelectionContext
    map::CoverageMap
    old_sources::Vector{Located}
    new_tests::Vector{Located}
    suite_files::Dict{String, Set{String}}
    runnable::Set{String}
    test_binders::Vector{Located}
    static_names::Set{String}
    analysis_files::Vector{String}
end

function SelectionContext(
        map::CoverageMap,
        old_sources::AbstractVector{Located},
        new_tests::AbstractVector{Located},
        suite_files::AbstractDict{String, Set{String}},
        runnable::AbstractSet{String},
        analysis_files::AbstractVector{<:AbstractString},
    )::SelectionContext
    test_binders = [
        located
            for located in new_tests
            if located.item.kind in (:function, :binding, :other)
    ]
    static_names = static_closure(test_binders, analysis_files)
    return SelectionContext(
        map, collect(Located, old_sources), collect(Located, new_tests),
        Dict{String, Set{String}}(suite_files), Set{String}(runnable), test_binders, static_names, String[analysis_files...],
    )
end

"The regex text of the folders written before a name in a path. The name of a variable in a string (`\$name`) is no part of a path."
const WRITTEN_FOLDERS = "(?<![\\w.\$-])((?:\\\$?[\\w.-]+/)*)"

"""
    names_file(text, path)

Whether `text` holds the name of the file `path`. The folders written before the name
(`data/a.csv`) must be the file's own, back to one that is relative (`..`) or computed
(`\$dir/a.csv`). A file other than a `.jl` file also answers to its folders (`names_folder`):
code can list a folder or compute a name in it.
"""
function names_file(text::AbstractString, path::AbstractString)::Bool
    folders..., name = split(path, '/')
    if occursin(name, text)
        written = Regex(WRITTEN_FOLDERS * quoted(name) * "(?![\\w-]|\\.\\w)")
        if any(found -> own_folders(text, found, folders), eachmatch(written, text))
            return true
        end
    end
    return !endswith(path, ".jl") && any(place -> names_folder(text, folders[1:place], [folders[(place + 1):end]; name]), eachindex(folders))
end

"Whether the folders that `found` holds before a name in `text` can be the file's `folders`."
function own_folders(text::AbstractString, found::RegexMatch, folders::AbstractVector{<:AbstractString})::Bool
    # Only a path that starts elsewhere (an absolute or computed one) can hold more folders than the file's.
    anchored = found.offset > 1 && text[prevind(text, found.offset)] == '/'
    parts = split(found[1], '/'; keepempty = false)
    return folders_agree(parts, folders) && (anchored || length(parts) <= length(folders) || any(relative_part, parts))
end

"The ends of a folder's name in a string: the string's own end, or a computed name after it."
const FOLDER_ENDS = ("\"", "/\"", "/\$")

"""
    names_folder(text, folders, inside)

Whether a string in `text` ends with the folder `folders` or goes on with a computed name.
`inside` is the rest of a file's path. In a `joinpath`, the strings that follow must agree with it:
`joinpath("data", "b.csv")` names no other file of `data`.
"""
function names_folder(text::AbstractString, folders::AbstractVector{<:AbstractString}, inside::AbstractVector{<:AbstractString})::Bool
    outer..., name = folders
    if !any(ending -> occursin(name * ending, text), FOLDER_ENDS)
        return false
    end
    return any(eachmatch(Regex(WRITTEN_FOLDERS * quoted(name) * "(?:/?\"|/(?=\\\$))"), text)) do found
        if !own_folders(text, found, outer)
            return false
        end
        if !endswith(found.match, '"') || !occursin(r"\bjoinpath\((?:[^()]|(\((?:[^()]|(?1))*\)))*$", SubString(text, 1, prevind(text, found.offset)))
            return true
        end
        following = match(r"^(?:\s*,\s*\"[^\"$\\]*\")*", SubString(text, found.offset + ncodeunits(found.match))).match
        parts = collect(Iterators.flatten(split(literal[1], '/'; keepempty = false) for literal in eachmatch(r"\"([^\"]*)\"", following)))
        return length(parts) <= length(inside) && all(splat(==), zip(parts, inside))
    end
end

"The texts that a file holds if it names one of `paths` by `names_file`."
function written_names(paths::AbstractVector{<:AbstractString})::Vector{String}
    folders = unique(folder for path in paths if !endswith(path, ".jl") for folder in split(dirname(path), '/'; keepempty = false))
    return unique!([String.(basename.(paths)); [folder * ending for folder in folders for ending in FOLDER_ENDS]])
end

"""
The text of `located` without its `include("file.jl")` calls that load one of `paths`. Such a call
names that file alone, and a file elsewhere with the same name is another one.
"""
function without_includes(located::Located, paths::AbstractSet{<:AbstractString})::String
    return replace(
        located.item.text, r"(?<![\w.])include\(\s*\"[^\"$\\]+\"\s*\)" => call -> begin
            written = split(call, '"')[2]
            slashed(normpath(joinpath(dirname(located.path), written))) in paths ? "" : call
        end
    )
end

"Whether `item` is an `include` and nothing else, also as a statement of a test setup (`also_defining`)."
function include_statement(item::Item)::Bool
    (; items) = contents(item.text)
    return items !== nothing && length(items) == 1 && only(items).kind == :include
end

"Whether a folder of a written path is relative or computed."
relative_part(part::AbstractString)::Bool = part in (".", "..") || startswith(part, '$')

"Whether the folders `written` in a path can be the last of `folders`. A name with a space shows only its end."
function folders_agree(written::AbstractVector{<:AbstractString}, folders::AbstractVector{<:AbstractString})::Bool
    for (part, folder) in zip(reverse(written), reverse(folders))
        if relative_part(part)
            return true
        end
        if !endswith(folder, part)
            return false
        end
    end
    return true
end

"The regex text that matches `name` itself."
quoted(name::AbstractString)::String = string("\\Q", replace(name, "\\E" => "\\E\\\\E\\Q"), "\\E")

"""
    naming_files(snapshot, sources, files; ends)

The paths `files`, and each `.jl` file of `snapshot` outside the directories `sources` that
names one of them. This repeats for the files found: a script that includes or reads a changed
file changes with it. Each path comes with the ones among `files` that it leads to. The search
does not go through the paths `ends`.
"""
function naming_files(
        snapshot::Snapshot,
        sources::AbstractVector{<:AbstractString},
        files::AbstractVector{<:AbstractString};
        ends::AbstractSet{<:AbstractString} = Set{String}(),
    )::Dict{String, Set{String}}
    known = Dict{String, Set{String}}(file => Set([file]) for file in files)
    fresh = copy(known)
    while !isempty(fresh)
        found = Dict{String, Set{String}}()
        for path in files_holding(snapshot, written_names(collect(keys(fresh))))
            if path in ends || any(within(path, dir) for dir in sources)
                continue
            end
            text = read_file(snapshot, path)
            origins = union(Set{String}(), (origin for (file, origin) in fresh if names_file(text, file))...)
            gained = setdiff(origins, get(known, path, Set{String}()))
            if !isempty(gained)
                found[path] = gained
            end
        end
        mergewith!(union, known, found)
        fresh = found
    end
    return known
end

"""
Those of `files` that the runner names, itself or through a script other than the test files
`test_paths`. What a runner reads or includes can set a constant or a variable for every test,
which leaves no trace in a map.
"""
function runner_files(
        snapshot::Snapshot, runner::AbstractString, sources::AbstractVector{<:AbstractString},
        test_paths::AbstractSet{<:AbstractString}, files::AbstractVector{<:AbstractString},
    )::Vector{String}
    others = filter(path -> path != runner && !(path in test_paths), files)
    return isempty(others) ? String[] : sort!(collect(get(naming_files(snapshot, sources, others; ends = test_paths), runner, Set{String}())))
end

"The `.jl` files of `snapshot` that hold any of `texts`."
function files_holding(snapshot::Snapshot, texts::AbstractVector{<:AbstractString})::Vector{String}
    patterns = collect(String, Iterators.flatten((("-e", text) for text in texts)))
    # `--untracked` passes over a tracked file that an exclude rule matches, so the tracked files get a search of their own.
    places = isempty(snapshot.revision) ? [String[], ["--untracked"]] : [[snapshot.revision]]
    prefix = isempty(snapshot.revision) ? "" : string(snapshot.revision, ":")
    found = String[]
    for place in places
        output = IOBuffer()
        search = run(pipeline(ignorestatus(`git -C $(snapshot.root) -c core.quotepath=off --no-pager grep -l -F $patterns $place -- "*.jl"`); stdout = output))
        # `git grep` exits with 1 when nothing matches.
        if search.exitcode > 1
            error("git grep failed in ", snapshot.root, " with exit code ", search.exitcode)
        end
        append!(found, (String(chopprefix(line, prefix)) for line in eachsplit(String(take!(output)), '\n'; keepempty = false)))
    end
    return unique!(found)
end

"""
The selection of a change set with no reason of its own (`full`) to run the full suite. With `edit`, the change to its
source file is replaced by `edit` (left out when `edited` is false: the file is as in the old
tree).
"""
function select_change_set(
        context::SelectionContext,
        set::ChangeSet,
        edit::Union{Nothing, Delta} = nothing,
        edited::Bool = false,
    )::Selection
    kept = [
        index for index in eachindex(set.changes)
            if edit === nothing || set.changes[index].path != edit.path
    ]
    source_deltas = Delta[set.deltas[index] for index in kept if set.classes[index] == :source]
    if edit !== nothing && edited
        push!(source_deltas, edit)
    end
    loaded = load_reasons(source_deltas)
    if !isempty(loaded)
        return full_selection(set, loaded)
    end
    test_deltas = Delta[set.deltas[index] for index in kept if set.classes[index] == :test]
    any_scanned = any(endswith(set.changes[index].path, ".jl") || set.classes[index] == :fixture for index in kept) || (edit !== nothing && edited)
    return select_deltas(context, source_deltas, test_deltas, set.files, set.loose, set.reloaded, any_scanned)
end

"""
    select_deltas(context, source_deltas, test_deltas, files, loose, reloaded, any_scanned)

The selection for a change that is not a full-suite one, by the rules of `select_testsets`.
`files` are the other files it changes, `loose` those that no delta explains, and `reloaded` those that load in another way (`ChangeSet`).
`any_scanned` tells whether it changes a file that a scan can read (`selection_context`).
"""
function select_deltas(
        context::SelectionContext,
        source_deltas::AbstractVector{Delta},
        test_deltas::AbstractVector{Delta},
        files::AbstractVector{<:AbstractString},
        loose::AbstractVector{<:AbstractString},
        reloaded::AbstractVector{<:AbstractString},
        any_scanned::Bool,
    )::Selection
    map = context.map
    old_sources = context.old_sources
    new_tests = context.new_tests
    runnable = context.runnable
    changed = collect(
        Located, Iterators.flatten(
            (
                [Located(delta.path, item) for item in delta.old_hit if item.kind == :function]
                    for delta in source_deltas
            )
        )
    )
    lacking = [
        located
            for located in changed
            if isempty(mapped_file(map, located.path, located.item))
    ]
    executed = [
        located
            for located in changed
            if !isempty(mapped_file(map, located.path, located.item))
    ]
    added = collect(Located, Iterators.flatten((added_functions(delta) for delta in source_deltas)))
    absent = vcat(
        lacking,
        [
            located
                for located in added
                if isempty(mapped_file(map, located.path, located.item))
        ],
    )
    absent_lines = [
        string(
            "`",
            located.item.name,
            "` (",
            describe_item(located.path, located.item),
            ")",
        )
            for located in absent
    ]
    run_reasons = collect(
        Pair{String, String}, Iterators.flatten(
            (
                by_coverage(
                    map,
                    located.path,
                    located.item,
                    "runs changed `" * located.item.name * "`",
                )
                    for located in executed
            )
        )
    )
    uncovered = [
        string(
            "changed function `",
            located.item.name,
            "` (",
            describe_item(located.path, located.item),
            "): no testset ran it",
        )
            for located in executed
            if isempty(covering(map, located.path, located.item))
    ]

    widened = unique(
        vcat(
            collect(String, Iterators.flatten((widened_names(delta) for delta in source_deltas))),
            [located.item.name for located in lacking],
        )
    )
    dispatch_reasons = collect(
        Pair{String, String}, Iterators.flatten(
            (
                by_coverage(
                    map,
                    located.path,
                    located.item,
                    "dispatch: methods of `" * located.item.name * "` changed",
                )
                    for located in old_sources
                    if located.item.kind == :function && located.item.name in widened
            )
        )
    )

    source_seeds = Set(
        collect(String, Iterators.flatten((delta_names(delta) for delta in source_deltas)))
    )
    source_binders = [
        located
            for located in old_sources
            if located.item.kind in (:binding, :other)
    ]
    named_in_binding = [
        key
            for binder in source_binders
            if any(names_file(binder.item.text, file) for file in files)
            for key in binding_keys(binder.item)
    ]
    source_names = name_closure(union(source_seeds, named_in_binding), source_binders)
    # The package's load runs the files its sources include. A script's includes run for the testsets that run its functions;
    # a delta selects by itself.
    package_paths = Set{String}(located.path for located in old_sources if !(located.path in map.scripts))
    own_include = any(old_sources) do (; item)
        item.kind == :function ? last(split(item.name, '.')) == "include" : "include" in binding_keys(item)
    end
    including = [
        (; located, text = own_include ? located.item.text : without_includes(located, package_paths))
            for located in old_sources
            if located.item.kind != :function && occursin(r"\binclude\(", located.item.text)
    ]
    included = Pair{String, String}[
        name => string(located.path in package_paths ? "the package" : "a script that it runs", " includes changed file `", file, "` (", describe_item(located.path, located.item), ")")
            for (; located, text) in including
            for file in (located.path in package_paths ? files : loose)
            if names_file(text, file)
            for name in (located.path in package_paths ? keys(map.testsets) : running(map, located.path))
    ]
    append!(included, [name => "runs `$path`, whose load changed" for (; path) in filter(has_effects, source_deltas) if path in map.scripts for name in running(map, path)])
    file_reasons = Pair{String, String}[
        reason
            for located in old_sources
            if located.item.kind == :function
            for file in files
            if names_file(located.item.text, file)
            for reason in by_coverage(map, located.path, located.item, string("runs `", located.item.name, "`, which names changed file `", file, "`"))
    ]
    mention_reasons = collect(
        Pair{String, String}, Iterators.flatten(
            (
                by_coverage(
                    map,
                    located.path,
                    located.item,
                    "mentions changed definition `" *
                        first(sort(collect(intersect(located.item.mentions, source_names)))) *
                        "`",
                )
                    for located in old_sources
                    if located.item.kind == :function &&
                    !isdisjoint(located.item.mentions, source_names)
            )
        )
    )

    written_reasons = Pair{String, String}[
        name => "runs a method that a statement naming `" * first(sort!(collect(intersect(coverage.names, source_names)))) * "` wrote"
            for (name, coverage) in map.testsets
            if !isdisjoint(coverage.names, source_names)
    ]

    new_testsets = [located for located in new_tests if located.item.kind == :testset]
    edited = [
        item.name => string("edited testset (", describe_item(delta.path, item), ")")
            for delta in test_deltas
            for item in delta.new_hit
            if item.kind == :testset
    ]
    if map.layout.kind == :suites
        # A suite is its whole file and the files it includes: a code change in any edits it.
        members = context.suite_files
        append!(
            edited,
            [
                located.item.name => string("edited suite (", delta.path, ")")
                    for located in new_testsets
                    for delta in test_deltas
                    if delta.path in members[located.item.name] &&
                    !isempty(vcat(delta.old_hit, delta.new_hit))
            ],
        )
    end
    helper_seeds = Set(
        collect(String, Iterators.flatten((vcat(delta_names(delta), signature_modules(delta)) for delta in test_deltas)))
    )
    helper_functions = collect(
        String, Iterators.flatten(
            (
                [
                    item.name
                        for item in vcat(delta.old_hit, delta.new_hit)
                        if item.kind == :function
                ]
                    for delta in test_deltas
            )
        )
    )
    test_binders = context.test_binders
    fixture_seeds = Set(
        collect(
            String, Iterators.flatten(
                (
                    binding_keys(binder.item)
                        for binder in test_binders
                        if any(file -> names_file(binder.item.text, file) && (file in reloaded || !include_statement(binder.item)), files)
                )
            )
        )
    )
    test_names = name_closure(
        union(
            helper_seeds,
            Set(helper_functions),
            source_names,
            Set(widened),
            fixture_seeds,
        ),
        test_binders,
    )
    use_reasons = [
        located.item.name =>
            "mentions changed `" *
            first(sort(collect(intersect(located.item.mentions, test_names)))) *
            "`"
            for located in new_testsets
            if !isdisjoint(located.item.mentions, test_names)
    ]
    unreached = [
        name
            for name in widened
            if !any(
                endswith(last(pair), string("`", name, "` changed"))
                for pair in dispatch_reasons
            ) &&
            !any(name in located.item.mentions for located in new_testsets)
    ]
    unreached_lines = [
        string(
            "new or re-signed function `",
            name,
            "`: no testset ran a method of it or names it",
        )
            for name in unreached
    ]
    fixture_reasons = [
        located.item.name => "names changed file `" * file * "`"
            for located in new_testsets
            for file in files
            if names_file(located.item.text, file)
    ]
    new_reasons = [
        located.item.name => NEW_TESTSET_REASON
            for located in new_testsets
            if !haskey(map.testsets, located.item.name)
    ]
    static_names = context.static_names
    static_reasons = [
        located.item.name => STATIC_ANALYSIS_REASON
            for located in new_testsets
            if any_scanned && static_user(located.item, static_names, context.analysis_files)
    ]
    weak_reasons = [name => PARTIAL_COVERAGE_REASON * entry.status for (name, entry) in map.testsets if any_scanned && entry.status != "ok"]

    every = vcat(
        run_reasons,
        dispatch_reasons,
        mention_reasons,
        written_reasons,
        edited,
        use_reasons,
        fixture_reasons,
        file_reasons,
        included,
        new_reasons,
        static_reasons,
        weak_reasons,
    )
    reasons = [pair for pair in every if first(pair) in runnable]
    weak = sort([name for (name, entry) in map.testsets if entry.status != "ok"])
    notes = [
        string(
            "map testset `",
            name,
            "` has status ",
            map.testsets[name].status,
            ": its coverage may be partial",
        )
            for name in weak
    ]
    return Selection(
        reasons,
        String[],
        vcat(uncovered, unreached_lines),
        notes,
        length(changed) + length(added),
        absent_lines,
    )
end

"""
    retest_pattern(names)

A regex selecting exactly the top-level testsets called `names`. ReTest matches a pattern
against a testset's subject, `/name` for a top-level testset and `/name/inner` for one
nested in it, so each name sits between the leading `/` and the end or the next `/`.
"""
function retest_pattern(names::AbstractVector{<:AbstractString})::String
    return string("^/(", join(quoted.(names), '|'), ")(/|\$)")
end

"A regex matching exactly the bare names `names`, as test-item runners match them (ReTestItems' `name`)."
test_item_pattern(names::AbstractVector{<:AbstractString})::String = string("\\A(?:", join(quoted.(names), '|'), ")\\z")

"""
    runner_arguments(layout, names)

The runner's arguments selecting the testsets `names`: the suite paths themselves for suite
files, one regex of bare names for test items, else one ReTest regex.
"""
function runner_arguments(layout::Layout, names::AbstractVector{<:AbstractString})::Vector{String}
    if layout.kind == :suites
        return String[names...]
    end
    return [layout.kind == :items ? test_item_pattern(names) : retest_pattern(names)]
end

const NEW_TESTSET_REASON = "new testset, not in the map"
const STATIC_ANALYSIS_REASON = "static analysis: reads or analyzes files, one of them changed"
const PARTIAL_COVERAGE_REASON = "map status is "

"""
    affected_testsets(selection)

The testsets a selection selects because the change reaches them, sorted: without those it
selects whatever changed (a static-analysis testset for any `.jl` change, one whose map
coverage is partial) or because the map lacks them. A testset under such a rule that the
change also reaches by another (it runs changed code, its code was edited) is kept.
"""
function affected_testsets(selection::Selection)::Vector{String}
    blind = (NEW_TESTSET_REASON, STATIC_ANALYSIS_REASON, PARTIAL_COVERAGE_REASON)
    return sort(
        unique(
            name for (name, reason) in selection.reasons
                if !any(startswith(reason, rule) for rule in blind)
        )
    )
end

"The names of the testsets a selection selects, sorted."
testset_names(selection::Selection)::Vector{String} = sort(unique(first.(selection.reasons)))

# ---------------------------------------------------------------------------------------
# Edit selection: one in-memory edit of the working tree at a time
# ---------------------------------------------------------------------------------------

"""
    EditSelector(root; map = "test-impact-map.toml", build = true)

Selects the map's testsets for in-memory edits of the working tree's source files, one edit
at a time, as a mutation tester makes them: `select_edit(selector, path, text)` is the
selection `select` makes from the map's commit to the working tree with `path` holding `text`.
So it includes what the working tree already changes since the map's commit, as `select`
does; a map whose commit is the working tree's adds nothing. The trees and the change between
them are read once, here, so an edit costs the parse of the one file it changes.

`map` is relative to `root`. With `build`, an absent map is built statically at `HEAD`, as
`select` builds one. A map whose commit git no longer has cannot be compared with the working
tree: it raises an error (refresh or rebuild the map).
"""
struct EditSelector
    root::String
    map::CoverageMap
    context::SelectionContext
    change::ChangeSet
    texts::Dict{String, String}          # each working-tree source file's text at the map's commit
    items::Dict{String, Vector{Item}}    # and its items there
    present::Set{String}                 # the files among them the map's commit holds
end

function EditSelector(
        root::AbstractString;
        map::AbstractString = DEFAULT_MAP,
        build::Bool = true,
    )::EditSelector
    root = abspath(root)
    map_path = abspath(root, map)
    if build
        StaticMap.ensure_map(root, map_path, String[])
    end
    coverage = read_map(map_path)
    if !commit_exists(root, coverage.commit)
        error("the map's commit ", coverage.commit, " is not in the repository: refresh or rebuild the map")
    end
    set = change_set(root, coverage, coverage.commit, "")
    context = selection_context(coverage, set.old_snapshot, set.new_snapshot, set.new_tests; any_scanned = true)
    present = Set(snapshot_source_files(set.old_snapshot, coverage.sources))
    texts = Dict{String, String}()
    items = Dict{String, Vector{Item}}()
    for path in snapshot_source_files(set.new_snapshot, coverage.sources)
        held = path in present
        texts[path] = held ? read_file(set.old_snapshot, path) : ""
        items[path] = items_at(set.old_snapshot, path, held)
    end
    return EditSelector(root, coverage, context, set, texts, items, present)
end

"The testsets an edit selector can select: those of the working tree's tests, sorted."
testset_names(selector::EditSelector)::Vector{String} = sort(collect(selector.context.runnable))

"""
    select_edit(selector, path, text)

The selection for the edit that makes source file `path` (relative to the root, `/`-separated)
hold `text`, everything else as the selector found it. A script outside the source directories
raises an error, also when the map covers it. A `text` that does not parse raises an
error, as a file that does not parse stops `select`.
"""
function select_edit(
        selector::EditSelector,
        path::AbstractString,
        text::AbstractString,
    )::Selection
    path = path_option(path)
    if !haskey(selector.texts, path)
        error(path, " is not a source file of the map (sources: ", join(selector.map.sources, ", "), ")")
    end
    new_items = source_items(text, path)
    if !isempty(selector.change.full)
        return full_selection(selector.change, selector.change.full)
    end
    original = selector.texts[path]
    # The hunks come from git, as `select`'s do, then pass through the same item delta.
    delta = items_delta(path, selector.items[path], new_items, text_hunks(selector.root, original, text))
    edited = !(path in selector.present) || text != original
    return select_change_set(selector.context, selector.change, delta, edited)
end

"""
    text_hunks(root, old, new)

The hunks of the diff from text `old` to text `new`: git's, with the flags of every diff
the selector reads (`git diff --no-index` on two temporary files, run in `root` so the
repository's diff settings apply).
"""
function text_hunks(root::AbstractString, old::AbstractString, new::AbstractString)::Vector{Hunk}
    if old == new
        return Hunk[]
    end
    return mktempdir() do dir
        old_path = joinpath(dir, "old.jl")
        new_path = joinpath(dir, "new.jl")
        write(old_path, old)
        write(new_path, new)
        # `--no-index` exits 1 when the files differ.
        command = ignorestatus(`git -C $root -c core.quotepath=off --no-pager diff --no-index $DIFF_FLAGS $old_path $new_path`)
        output = read(command, String)
        changes = parse_diff(output)
        # Different texts always give a header, but keep an empty parse harmless.
        return isempty(changes) ? Hunk[] : only(changes).hunks
    end
end

function report(
        io::IO,
        map::CoverageMap,
        selection::Selection,
        base::AbstractString,
        target::AbstractString,
    )::Nothing
    names = sort(unique(first.(selection.reasons)))
    println(
        io,
        "map commit ",
        first(map.commit, 12),
        " (",
        length(map.testsets),
        " testsets); diff ",
        first(base, 12),
        " -> ",
        isempty(target) ? "working tree" : first(target, 12),
    )
    for reason in selection.full
        println(io, "FULL SUITE: ", reason)
    end
    println(
        io,
        "map lacks ",
        length(selection.lacking),
        " of ",
        selection.changed,
        " changed functions",
    )
    for line in selection.lacking
        println(io, "  not in map: ", line)
    end
    for line in selection.uncovered
        println(io, "UNCOVERED: ", line)
    end
    for line in selection.notes
        println(io, "note: ", line)
    end
    println(io, "selected ", length(names), " testsets")
    for name in names
        reasons = unique(
            [
                reason
                    for (testset, reason) in selection.reasons
                    if testset == name
            ]
        )
        shown = join(first(reasons, 3), "; ")
        println(
            io,
            "  ",
            name,
            "  <- ",
            shown,
            length(reasons) > 3 ? string("; +", length(reasons) - 3, " more") : "",
        )
    end
    return nothing
end

# ---------------------------------------------------------------------------------------
# Map building
# ---------------------------------------------------------------------------------------

function relative_path(root::AbstractString, file::AbstractString)::String
    path = slashed(file)
    for prefix in slashed.((root, realpath(root)))
        if startswith(path, string(prefix, "/"))
            return String(chopprefix(path, string(prefix, "/")))
        end
    end
    return ""
end

function is_hit(row::AbstractString)::Bool
    return startswith(row, "DA:") && parse(Int, split(chopprefix(row, "DA:"), ',')[2]) > 0
end

function record_lines(record::AbstractString, root::AbstractString)::Pair{
        String,
        Vector{Int},
    }
    rows = split(record, '\n')
    files = [chopprefix(row, "SF:") for row in rows if startswith(row, "SF:")]
    if isempty(files)
        return "" => Int[]
    end
    hit = [
        parse(Int, first(split(chopprefix(row, "DA:"), ',')))
            for row in rows
            if is_hit(row)
    ]
    return relative_path(root, String(first(files))) => hit
end

"""
    lcov_files(text, root, sources)

The executed lines of every file under one of the `sources` directories of `root`, from an
LCOV tracefile.
"""
function lcov_files(
        text::AbstractString,
        root::AbstractString,
        sources::AbstractVector{<:AbstractString},
    )::Dict{String, Vector{Int}}
    records = [record_lines(record, root) for record in split(text, "end_of_record")]
    return Dict(
        file => lines
            for (file, lines) in records
            if !isempty(lines) && any(within(file, dir) for dir in sources)
    )
end

"Polls a child process; `timedwait` stops when it returns true."
struct Exited
    process::Base.Process
end

(exited::Exited)()::Bool = !Base.process_running(exited.process)

"""
One testset's coverage run: a fresh Julia process running `runner` in `project` on the
testset's `runner_arguments` under `layout`, with an LCOV tracefile of its
own, counting lines only under `covered` (an `@path` selector, so dependencies keep their
package images). Julia 1.13 matches the selector
against real paths: a path through a symlink counts nothing.
"""
struct Worker
    root::String
    runner::String
    project::String
    layout::Layout
    logs::String
    timeout::Int
    sources::Vector{String}
    covered::String
    environment::Vector{Pair{String, String}}
    spans::Dict{String, Vector{UnitRange{Int}}}
end

"""
    executes(sorted, span)

Whether any of the sorted line numbers falls in `span`.
"""
function executes(sorted::AbstractVector{Int}, span::UnitRange{Int})::Bool
    position = searchsortedfirst(sorted, first(span))
    return position <= length(sorted) && sorted[position] <= last(span)
end

"""
    executed_positions(lines, spans)

The positions (as `ranges_text` writes them) of the `spans`, a file's functions in file
order, that contain an executed line.
"""
function executed_positions(
        lines::AbstractVector{Int},
        spans::AbstractVector{UnitRange{Int}},
    )::String
    sorted = sort(lines)
    return ranges_text(
        [
            position
                for (position, span) in enumerate(spans)
                if executes(sorted, span)
        ]
    )
end

"The functions of a source file, in file order."
function file_functions(snapshot::Snapshot, path::AbstractString)::Vector{Item}
    return [item for item in items_at(snapshot, path, true) if item.kind == :function]
end

function (worker::Worker)(name::AbstractString)::Pair{String, Dict{String, Any}}
    stem = first(bytes2hex(SHA.sha1(name)), 12)
    # A fresh tracefile name, so no earlier run's coverage can be read.
    info = tempname(worker.logs) * ".info"
    log = joinpath(worker.logs, stem * ".log")
    # `environment` (for ReTest-style runners, a variable that keeps the testset in this
    # coverage-flagged process: distributed workers would start without the coverage flags).
    command = addenv(
        Cmd(
            `$(Base.julia_cmd()) --project=$(joinpath(worker.root, worker.project)) --startup-file=no --threads=2 --code-coverage=@$(worker.covered) --code-coverage=$info $(joinpath(worker.root, worker.runner)) $(runner_arguments(worker.layout, [name]))`;
            dir = worker.root,
        ),
        worker.environment...,
    )
    started = time_ns()
    process = run(pipeline(command; stdout = log, stderr = log); wait = false)
    outcome = timedwait(Exited(process), worker.timeout)
    if outcome == :timed_out
        kill(process, Base.SIGINT)
        if timedwait(Exited(process), min(120, worker.timeout)) == :timed_out
            kill(process, Base.SIGKILL)
        end
    end
    wait(process)
    milliseconds = div(Int(time_ns() - started), 1_000_000)
    lines = Dict{String, Vector{Int}}()
    if isfile(info)
        lines = lcov_files(read(info, String), worker.root, worker.sources)
    end
    rm(info; force = true)
    status = "failed"
    if success(process)
        status = "ok"
    end
    if outcome == :timed_out
        status = "timeout"
    end
    if status == "ok" && isempty(lines)
        status = "no-coverage"
    end
    println(stderr, "[Fallout] ", status, " ", milliseconds, " ms  ", name)
    return String(name) => Dict{String, Any}(
        "status" => status,
        "ms" => milliseconds,
        "functions" => Dict{String, Any}(
            file => executed_positions(covered, get(worker.spans, file, UnitRange{Int}[]))
                for (file, covered) in lines
        )
    )
end

function jl_files(root::AbstractString, dir::AbstractString)::Vector{String}
    found = [
        slashed(relpath(joinpath(folder, file), root))
            for (folder, _, files) in walkdir(joinpath(root, dir))
            for file in files
            if endswith(file, ".jl")
    ]
    return sort(found)
end

"""
    build_map(root, out; tests, suites, suite_pattern, sources, runner, project, jobs, timeout, only, shard, shards, commit, environment)

Run every top-level testset of `tests` (found statically, following literal includes), or
with `suites` every file under that directory whose name matches `suite_pattern`, in its
own process, running `runner` in the Julia project `project` (relative to `root`), and write
the map to `out`. Testsets are ordered by source length and dealt
round-robin into `shards` shards; this call runs shard `shard` (`merge` joins the shards'
maps). The shard's smallest testset runs alone first, so the coverage-flagged
precompilation finishes before the rest start together. The map lists the functions of every
`.jl` file under `sources` (as parsed in `root`) and records, per testset, which ran.
"""
function build_map(
        root::AbstractString,
        out::AbstractString;
        tests::AbstractString,
        suites::AbstractString,
        suite_pattern::AbstractString,
        sources::AbstractVector{<:AbstractString},
        runner::AbstractString,
        project::AbstractString,
        jobs::Integer,
        timeout::Integer,
        only::AbstractVector{<:AbstractString},
        shard::Integer,
        shards::Integer,
        commit::AbstractString,
        environment::AbstractVector{Pair{String, String}},
        names::Union{Nothing, AbstractVector{<:AbstractString}} = nothing,
        carried::AbstractDict{String, TestsetCoverage} = Dict{String, TestsetCoverage}(),
    )::Nothing
    layout = Layout(root; tests, suites, suite_pattern)
    require_committed(root, commit, layout, runner, sources, project)
    located = test_items(Snapshot(String(root), ""), layout)
    testsets = [entry for entry in located if entry.item.kind == :testset]
    dynamic = [
        describe_item(entry.path, entry.item)
            for entry in testsets
            if isempty(entry.item.name)
    ]
    if !isempty(dynamic)
        error(
            "testsets with a computed name cannot be selected by name: ",
            join(dynamic, ", "),
        )
    end
    hidden = [
        describe_item(entry.path, entry.item)
            for entry in located
            if entry.item.kind == :other && occursin("@testset", entry.item.text)
    ]
    for place in hidden
        println(
            stderr,
            "[Fallout] warning: testsets inside control flow are not mapped: ",
            place,
        )
    end
    spans = Dict(
        name => sum(
            entry.item.last - entry.item.first
                for entry in testsets
                if entry.item.name == name
        )
            for name in unique([entry.item.name for entry in testsets])
    )
    chosen = names
    names = first.(sort(collect(spans); by = last))
    if chosen !== nothing
        # A refresh names exactly the testsets to run, smallest first like a build.
        names = [name for name in names if name in chosen]
    else
        names = [
            name
                for name in names
                if isempty(only) || any(occursin(part, name) for part in only)
        ][shard:shards:end]
    end
    if isempty(names) && chosen === nothing
        error(
            "no testset matches --only ",
            join(only, ", "),
            " in shard ",
            shard,
            "/",
            shards,
        )
    end
    logs = string(out, ".work")
    mkpath(logs)
    covered = realpath(joinpath(root, length(sources) == 1 ? first(sources) : ""))
    snapshot = Snapshot(String(root), "")
    paths = collect(String, Iterators.flatten((jl_files(root, dir) for dir in sources)))
    functions = Dict(path => file_functions(snapshot, path) for path in paths)
    definitions = Dict(
        path => String[item.header for item in items]
            for (path, items) in functions
    )
    line_spans = Dict(
        path => UnitRange{Int}[item.first:item.last for item in items]
            for (path, items) in functions
    )
    worker = Worker(
        String(root),
        String(runner),
        String(project),
        layout,
        logs,
        timeout,
        String[sources...],
        covered,
        environment,
        line_spans,
    )
    results = Pair{String, Dict{String, Any}}[]
    if !isempty(names)
        results = vcat(
            [worker(first(names))],
            asyncmap(worker, reverse(names[2:end]); ntasks = jobs),
        )
    end
    carried_entries = [
        name => Dict{String, Any}(
            "status" => entry.status,
            "ms" => entry.ms,
            "functions" => Dict{String, Any}(
                file => ranges_text(
                    [position for (position, header) in enumerate(definitions[file]) if header in headers]
                )
                    for (file, headers) in entry.functions
                    if haskey(definitions, file) && any(in(headers), definitions[file])
            ),
        )
            for (name, entry) in carried
    ]
    document = Dict{String, Any}(
        "meta" => Dict{String, Any}(
            layout_meta(layout)...,
            "commit" => commit,
            "built" => string(Dates.now()),
            "julia" => string(VERSION),
            "runner" => String(runner),
            "project" => String(project),
            "sources" => String[sources...],
            "environment" => environment_digest(root, sources, project),
        ),
        "definitions" => definitions,
        "testsets" => Dict{String, Any}(vcat(results, carried_entries)),
    )
    buffer = IOBuffer()
    TOML.print(buffer, document; sorted = true)
    write(out, take!(buffer))
    unhealthy = [
        name => result["status"]
            for (name, result) in results
            if result["status"] != "ok"
    ]
    println(
        stderr,
        "[Fallout] wrote ",
        out,
        ": ",
        length(results),
        " testsets, ",
        length(unhealthy),
        " not ok",
    )
    for (name, status) in unhealthy
        println(stderr, "[Fallout]   ", status, "  ", name)
    end
    return nothing
end

"""
    refresh_map(root, commit; map = "test-impact-map.toml", jobs, timeout = 3600, environment = [])

Bring the map up to the working tree, recorded at `commit`, a commit whose tree is the working
tree (one made through a throwaway index, say), and return the testsets it ran.

A coverage map keeps the coverage of every testset the change from the map's commit to the
working tree does not reach (`affected_testsets`), and runs the others, and any testset the
map lacks, under coverage as `build` does: a testset that runs no changed code executes what it
did. A change to `Project.toml` or `Manifest.toml`, tracked or not (the map records a digest of
them, `environment_digest`), or a map commit git no longer has, runs every testset. A static map
is rebuilt at `commit` with its recorded options; its cache re-infers only what changed. An
absent map is built statically. Nothing happens when the map's commit already holds the working
tree, its environment files are as recorded and, for a static map, the walker, Julia and Fallout
that built it are the ones running. `environment` is what `build --env` sets for each testset
process.
"""
function refresh_map(
        root::AbstractString,
        commit::AbstractString;
        map::AbstractString = DEFAULT_MAP,
        jobs::Integer = max(1, Sys.CPU_THREADS),
        timeout::Integer = 3600,
        environment::AbstractVector{Pair{String, String}} = Pair{String, String}[],
    )::Vector{String}
    root = abspath(root)
    map_path = abspath(root, map)
    if !isfile(map_path)
        StaticMap.build_at_commit(root, commit, map_path, String[])
        return sort(collect(keys(read_map(map_path).testsets)))
    end
    meta = TOML.parsefile(map_path)["meta"]
    old_commit = String(meta["commit"])
    project = String(get(meta, "project", "."))
    # An ignored Manifest is in no commit: compare the environment files themselves.
    environment_changed = get(meta, "environment", "") !=
        environment_digest(root, String[meta["sources"]...], project)
    builder_changed = haskey(meta, "static") &&
        get(meta, "builder_fingerprint", "") != StaticMap.builder_fingerprint()
    if commit_exists(root, old_commit) && isempty(code_changes(root, old_commit, Layout(meta), meta["runner"], String[meta["sources"]...], project; scripts = String[get(meta, "scripts", String[])...])) &&
            !environment_changed && !builder_changed
        return String[]
    end
    if haskey(meta, "compiled")
        error("only a process that has run the suite can rebuild ", map_path, " (`CompiledMap.build`)")
    end
    if haskey(meta, "static")
        StaticMap.build_at_commit(root, commit, map_path, StaticMap.rebuild_options(root, meta))
        return sort(collect(keys(read_map(map_path).testsets)))
    end
    old = read_map(map_path)
    tests = test_items(Snapshot(root, ""), old.layout)
    current = Set(located.item.name for located in tests if located.item.kind == :testset)
    reached = current
    if !environment_changed && commit_exists(root, old.commit)
        selection = select_testsets(root, old, old.commit, "")
        if isempty(selection.full)
            reached = Set(affected_testsets(selection))
        end
    end
    run = sort(collect(intersect(union(reached, setdiff(current, keys(old.testsets))), current)))
    carried = Dict(
        name => entry
            for (name, entry) in old.testsets
            if name in current && !(name in run)
    )
    build_map(
        root,
        map_path;
        old.layout.tests,
        old.layout.suites,
        old.layout.suite_pattern,
        sources = old.sources,
        runner = old.runner,
        project = old.project,
        jobs = jobs,
        timeout = timeout,
        only = String[],
        shard = 1,
        shards = 1,
        commit = commit,
        environment = environment,
        names = run,
        carried = carried,
    )
    return run
end

"Whether `root`'s repository holds `commit`."
commit_exists(root::AbstractString, commit::AbstractString)::Bool = success(
    pipeline(`git -C $root cat-file -e $(commit * "^{commit}")`; stdout = devnull, stderr = devnull)
)

"""
    code_changes(root, commit, layout, runner, sources, project)

The files that a map built at `commit` depends on and that differ in the working tree. These are
the runner, `.jl` files, environment files and files under the tests directory. A file that the
runner, the sources, the tests, the covered `scripts` or a script they name hold the name of counts too.
"""
function code_changes(
        root::AbstractString,
        commit::AbstractString,
        layout::Layout,
        runner::AbstractString,
        sources::AbstractVector{<:AbstractString},
        project::AbstractString;
        scripts::AbstractVector{<:AbstractString} = String[],
    )::Vector{String}
    paths = [change.path for change in file_changes(root, commit, "")]
    known(path::AbstractString)::Bool = path == runner || endswith(path, ".jl") || dependency_file(path, sources, project) || within(path, tests_directory(layout))
    others = filter(!known, paths)
    if isempty(others)
        return paths
    end
    snapshot = Snapshot(String(root), "")
    tests = test_items(snapshot, layout)
    items = vcat(
        tests,
        [Located(path, item) for path in covered_files(snapshot, sources, scripts) for item in items_at(snapshot, path, true)],
    )
    named = Set(runner_files(snapshot, runner, sources, Set(located.path for located in tests), others))
    for (file, origins) in naming_files(snapshot, sources, others)
        if any(names_file(located.item.text, file) for located in items)
            union!(named, origins)
        end
    end
    return filter(path -> known(path) || path in named, paths)
end

"Raise an error when the working tree differs from `commit` in a file that a map built there depends on."
function require_committed(
        root::AbstractString,
        commit::AbstractString,
        layout::Layout,
        runner::AbstractString,
        sources::AbstractVector{<:AbstractString},
        project::AbstractString;
        scripts::AbstractVector{<:AbstractString} = String[],
    )::Nothing
    if layout.kind == :items && any(within(dir, layout.tests) || within(layout.tests, dir) || dir == layout.tests for dir in sources)
        error("the tests directory ", layout.tests, " overlaps a source directory: a file is a test or a source")
    end
    uncommitted = code_changes(root, commit, layout, runner, sources, project; scripts)
    if !isempty(uncommitted)
        error(
            "the working tree differs from commit ", commit, " in ", join(uncommitted, ", "),
            "; commit the changes first, since the map credits its coverage to that commit",
        )
    end
    return nothing
end

"""
    merge_maps(out, inputs)

Join the maps of a sharded build into one. Every shard must come from the same commit and
list the same definitions; a testset mapped twice is an error.
"""
function merge_maps(out::AbstractString, inputs::AbstractVector{<:AbstractString})::Nothing
    documents = [TOML.parsefile(input) for input in inputs]
    for (input, document) in zip(inputs, documents)
        if get(document["meta"], "compiled", false)
            error(input, " comes from one process that ran the whole suite, so it is no shard to merge")
        end
    end
    reference = first(documents)
    for (input, document) in zip(inputs, documents)
        same_meta = all(
            get(document["meta"], key, nothing) == get(reference["meta"], key, nothing)
                for key in (
                    "commit",
                    "layout",
                    "tests",
                    "runner",
                    "project",
                    "suites",
                    "suite_pattern",
                    "sources",
                )
        )
        if !same_meta || document["definitions"] != reference["definitions"]
            error(
                input,
                " was built from another commit or other files than ",
                first(inputs),
            )
        end
    end
    names = collect(String, Iterators.flatten((collect(keys(document["testsets"])) for document in documents)))
    if !allunique(names)
        error(
            "testsets mapped by more than one shard: ",
            join(unique(name for name in names if count(==(name), names) > 1), ", "),
        )
    end
    merged = Dict{String, Any}(
        "meta" => reference["meta"],
        "definitions" => reference["definitions"],
        "testsets" => merge((document["testsets"] for document in documents)...),
    )
    buffer = IOBuffer()
    TOML.print(buffer, merged; sorted = true)
    write(out, take!(buffer))
    println(
        stderr,
        "[Fallout] merged ",
        length(inputs),
        " maps into ",
        out,
        ": ",
        length(names),
        " testsets",
    )
    return nothing
end

# ---------------------------------------------------------------------------------------
# Command line
# ---------------------------------------------------------------------------------------

"The map a command reads or writes without `--map`, relative to the root."
const DEFAULT_MAP = "test-impact-map.toml"

include("static.jl")
include("compiled.jl")

function option_values(
        args::AbstractVector{<:AbstractString},
        flag::AbstractString,
    )::Vector{String}
    positions = findall(==(flag), args)
    if any(position == lastindex(args) for position in positions)
        error(flag, " needs a value")
    end
    return [String(args[position + 1]) for position in positions]
end

function option_value(
        args::AbstractVector{<:AbstractString},
        flag::AbstractString,
        fallback::AbstractString,
    )::String
    values = option_values(args, flag)
    if isempty(values)
        return String(fallback)
    end
    return last(values)
end

const USAGE = """
usage: fallout.jl COMMAND [options]
  build   [--static] [--map MAP] [--root DIR] [--tests test/runtests.jl] [--suites DIR]
          [--suite-pattern REGEX] [--source src]...
          [--runner test/runtests.jl] [--project .] [--jobs N] [--timeout SECONDS] [--only SUBSTRING]...
          [--shard K/N] [--commit REV] [--env NAME=VALUE]...
          [--unresolved drop|follow-known|approximate] [--cache DIR|none]
          [--workers N] [--setup-file FILE] [--test-module NAME]
          [--extra-testset-macro NAME[=PREFIX]]... [--progress-interval SECONDS]
  merge   [--map MAP] --in SHARD_MAP --in SHARD_MAP ...
  select  [--map MAP] [--root DIR] [--base REV] [--to REV]
  run     the options of select; runs the selected testsets through the map's runner,
          in the map's project
--root defaults to the current directory and MAP to ROOT/test-impact-map.toml.
"""

"""
    main(args)

Run the `build`, `merge`, `select` or `run` command. Every failure (a file that does not parse,
a map that does not match the files) is an uncaught error, so the process exits nonzero with it.
"""
function main(args::AbstractVector{<:AbstractString})::Nothing
    root = abspath(option_value(args, "--root", pwd()))
    map_path = abspath(root, option_value(args, "--map", DEFAULT_MAP))
    command = ""
    if !isempty(args)
        command = first(args)
    end
    if command == "--static-build"
        static_options = StaticMap.parse_options(args)
        require_committed(root, static_options.commit, StaticMap.layout(static_options), static_options.runner, static_options.sources, static_options.project)
        StaticMap.build(static_options)
        return nothing
    end
    if command == "--static-worker"
        StaticMap.walk_part_command(args)
        return nothing
    end
    if command == "build"
        sources = option_values(args, "--source")
        if isempty(sources)
            sources = ["src"]
        end
        sources = path_option.(sources)
        suites = option_value(args, "--suites", "")
        shard = parse.(Int, split(option_value(args, "--shard", "1/1"), '/'))
        commits = option_values(args, "--commit")
        commit = ""
        if isempty(commits)
            commit = strip(git(root, "rev-parse", "HEAD"))
        else
            commit = last(commits)
        end
        if "--static" in args
            StaticMap.build_subprocess(args)
            return nothing
        end
        build_map(
            root,
            map_path;
            tests = path_option(option_value(args, "--tests", "test/runtests.jl")),
            suites = isempty(suites) ? "" : path_option(suites),
            suite_pattern = option_value(args, "--suite-pattern", DEFAULT_SUITE_PATTERN),
            sources = sources,
            runner = path_option(option_value(args, "--runner", "test/runtests.jl")),
            project = path_option(option_value(args, "--project", ".")),
            jobs = parse(
                Int,
                option_value(args, "--jobs", string(max(1, Sys.CPU_THREADS))),
            ),
            timeout = parse(Int, option_value(args, "--timeout", "3600")),
            only = option_values(args, "--only"),
            shard = first(shard),
            shards = last(shard),
            commit = commit,
            environment = [
                String(first(pair)) => String(last(pair))
                    for pair in split.(option_values(args, "--env"), '='; limit = 2)
            ],
        )
        return nothing
    end
    if command == "merge"
        merge_maps(map_path, abspath.(root, option_values(args, "--in")))
        return nothing
    end
    if command in ("select", "run")
        StaticMap.ensure_map(root, map_path, args)
        select_command(root, map_path, args, command == "run")
        return nothing
    end
    error(USAGE)
end

function select_command(
        root::AbstractString,
        map_path::AbstractString,
        args::AbstractVector{<:AbstractString},
        run_selected::Bool,
    )::Nothing
    map = read_map(map_path)
    target = option_value(args, "--to", "")
    if isempty(target)
        toplevel = realpath(strip(git(root, "rev-parse", "--show-toplevel")))
        if toplevel != realpath(root)
            error(
                "--root ",
                root,
                " is not a git checkout of its own (git sees ",
                toplevel,
                "); pass --to REV to compare two revisions",
            )
        end
    else
        target = strip(git(root, "rev-parse", "--verify", target * "^{commit}"))
    end
    if !isempty(option_values(args, "--trunk"))
        error("select takes no --trunk: it diffs from the map's commit, or from --base REV")
    end
    # The map's coverage describes the code at its commit, so any other base can miss a change.
    base = option_value(args, "--base", map.commit)
    base = strip(git(root, "rev-parse", "--verify", base * "^{commit}"))
    selection = select_testsets(root, map, String(base), String(target))
    report(stdout, map, selection, base, target)
    names = sort(unique(first.(selection.reasons)))
    arguments = runner_arguments(map.layout, names)
    if map.layout.kind != :suites
        println("pattern: ", only(arguments))
    end
    println(
        "run: julia --project=",
        map.project,
        " ",
        map.runner,
        " ",
        Base.shell_escape(arguments...),
    )
    if run_selected && !isempty(names)
        run(
            Cmd(
                `$(Base.julia_cmd()) --project=$(joinpath(root, map.project)) $(joinpath(root, map.runner)) $arguments`;
                dir = root,
            )
        )
    end
    return nothing
end

include("units.jl")

end # module
