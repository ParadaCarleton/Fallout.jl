const COMPILED_PACKAGE = """
module CompiledFixture
using WorkloadFixture: @compile_workload
struct Point
    x::Int
    Point(x) = new(x)
end
plain(x) = x + 1
@noinline nested(x) = plain(x) * 2
keyed(x; scale = 2) = x * scale
stored(x) = x - 1
task_body() = 7
in_task() = fetch(Threads.@spawn task_body())
apply(f, x) = f(x)
struct Adder <: Function
    by::Int
end
(adder::Adder)(x) = x + adder.by
const TABLE = Function[stored]
from_table(x) = (TABLE[1])(x)
callback(x) = 2x
make_rule() = [2.0]
const RULE = make_rule()
const RULES = (RULE, 1)
from_rules() = RULES[2]
eager() = 5
run_all(xs, f::F) where {F} = map(f, xs)
quoted() = getfield(@__MODULE__, :callback)(2)
unused(x) = x
macro made(name)
    return esc(:(\$name() = 3))
end
@made macro_made
module Rules
make_deep() = 4
const DEEP = make_deep()
read_deep() = DEEP
end
const OUTER = Rules.make_deep()
read_outer() = OUTER
module Few
export THRESHOLD
few() = 3
const THRESHOLD = few()
end
module Same
export THRESHOLD
same() = 3
const THRESHOLD = same()
end
module Ambiguous
using ..Few, ..Same
read_threshold() = THRESHOLD
end
module Renamed
import ..Ambiguous: THRESHOLD as BOUND
const DOUBLED = 2BOUND
read_doubled() = DOUBLED
end
helper() = 6
uses_helper() = helper()
const STATE = Ref(0)
initialize!() = (STATE[] = 1)
__init__() = (initialize!(); nothing)
const DEFAULTS = Ref(0)
register_defaults!() = (DEFAULTS[] = 1)
register_defaults!()
only_named() = 1
deeper(x) = x
other_box(x) = deeper(x)
this_box(x) = x
by_box(workers) = workers > 1000 ? Base.invokelatest(other_box, workers) : this_box(workers)
seed_fixture!() = (DEFAULTS[] += 1)
macro seed_fixture()
    return :(seed_fixture!())
end
only_precompiled() = 1
macro in_workload()
    return :(only_precompiled())
end
@compile_workload begin
    @in_workload
    only_precompiled()
end
nested_seed!() = (DEFAULTS[] += 1)
macro seed_nested()
    return :(nested_seed!())
end
nested_ready() = 1
struct Tagged{Tag} end
(tagged::Tagged)(x) = x
const TAGGED_HERE, TAGGED_ELSEWHERE = Tagged{:here}(), Tagged{:elsewhere}()
run_tagged(x) = Base.invokelatest(TAGGED_HERE, x)
skip_tagged(x) = x > 1000 ? Base.invokelatest(TAGGED_ELSEWHERE, x) : x
macro define_and_run(name)
    return esc(quote
        \$name() = 3
        run_beside!()
    end)
end
run_beside!() = (DEFAULTS[] += 1)
@define_and_run beside
expanded_call!() = (DEFAULTS[] += 1)
macro register_all()
    return :(expanded_call!())
end
@register_all
discarded_call!() = (DEFAULTS[] += 1)
const READY = (discarded_call!(); true)
assigned_call!() = (DEFAULTS[] += 1)
const ASSIGNED = assigned_call!()
const EXPANSIONS = Ref(0)
macro counted()
    EXPANSIONS[] += 1
    return nothing
end
@counted
only_compiled(x::Int) = x
Base.precompile(only_compiled, (Int,))
"A documented function."
documented() = 1
static_call!() = (DEFAULTS[] += 1)
@static if true
    static_call!()
    lazy() = only_named()
end
module Registry
register!() = nothing
precompile() = nothing
end
Registry.register!()
Registry.precompile()
struct Row
    rank::Int
end
Base.isless(left::Row, right::Row) = left.rank < right.rank
sort_rows() = sort([Row(2), Row(1)])
module Started
const COUNT = Ref(0)
count_up!() = (COUNT[] += 1)
__init__() = (count_up!(); nothing)
end
only_in_helper() = 1
only_through_setup() = 1
const OPTIONAL = missing
guarded(x) = ismissing(OPTIONAL) ? x : OPTIONAL(x, :name)
module Backend
decode() = 1
encode() = 1
end
default_handler() = 8
const HANDLERS = Dict{Symbol, Function}()
HANDLERS[:default] = default_handler
dispatch() = HANDLERS[:default]()
choose_handler() = plain
const CHOSEN = choose_handler()
run_chosen(x) = CHOSEN(x)
module Left
prepare() = 1
const DEFAULT = 2
read_default() = DEFAULT
end
module Right
prepare() = 3
const DEFAULT = prepare()
read_default() = DEFAULT
end
struct Handler end
(handler::Handler)(x) = x + 9
const HANDLER = Handler()
handled(x) = Base.invokelatest(HANDLER, x)
overloaded(x::Int) = 1
overloaded(x::String) = 2
overloaded(x::Symbol) = 3
overloaded(x::Float64) = 4
both() = overloaded(1) + overloaded(Base.inferencebarrier("text"))
end
"""

const COMPILED_ITEMS = """
@testsetup module Shared
include(joinpath(@__DIR__, "bounds.jl"))
include(joinpath(@__DIR__, "steps.jl"))
using CompiledFixture
through_setup() = CompiledFixture.plain(3)
hidden_in_setup() = CompiledFixture.only_through_setup()
const READY = CompiledFixture.eager()
CompiledFixture.@seed_fixture
module Seed
import CompiledFixture
CompiledFixture.@seed_nested
const READY = CompiledFixture.nested_ready()
end
end
@testitem "plain" begin
    CompiledFixture.nested(1)
end
@testitem "keyed" begin
    CompiledFixture.keyed(1; scale = 3)
end
@testitem "task" begin
    CompiledFixture.in_task()
end
@testitem "stored" begin
    CompiledFixture.apply(Base.inferencebarrier(CompiledFixture.stored), 2)
end
@testitem "callable" begin
    CompiledFixture.apply(Base.inferencebarrier(CompiledFixture.Adder(1)), 2)
end
@testitem "closure" begin
    CompiledFixture.run_all([1], x -> CompiledFixture.callback(x))
end
@testitem "point" begin
    CompiledFixture.Point(Base.inferencebarrier(1))
end
@testitem "setup" setup = [Shared] begin
    Shared.through_setup()
end
@testitem "setup by name" setup = [Shared] begin
    Base.invokelatest(Shared.hidden_in_setup)
end
@testitem "setup bound" setup = [Shared] begin
    Shared.BOUND
end
@testitem "setup step" setup = [Shared] begin
    Shared.FIRST
end
@testitem "loaded" begin
    CompiledFixture.from_rules()
end
@testitem "table" begin
    CompiledFixture.from_table(Base.inferencebarrier(2))
end
@testitem "made" begin
    CompiledFixture.macro_made()
end
@testitem "nested module" begin
    CompiledFixture.Rules.read_deep()
end
@testitem "named module" begin
    CompiledFixture.read_outer()
end
@testitem "equal constants" begin
    CompiledFixture.Ambiguous.read_threshold()
end
@testitem "renamed constant" begin
    CompiledFixture.Renamed.read_doubled()
end
@testitem "replaced" begin
    CompiledFixture.uses_helper()
end
@testitem "branch" begin
    CompiledFixture.by_box(2)
end
@testitem "tagged here" begin
    CompiledFixture.run_tagged(1)
end
@testitem "tagged elsewhere" begin
    CompiledFixture.skip_tagged(1)
end
@testitem "repeated" begin
    CompiledFixture.plain(1)
end
@testitem "repeated" begin
    CompiledFixture.nested(1)
end
@testitem "helper file" begin
    Base.invokelatest(Main.run_case)
end
@testitem "inner module" begin
    Base.invokelatest(Base.inferencebarrier(CompiledFixture.Backend.decode))
end
@testitem "field of a module" begin
    Base.invokelatest(Base.inferencebarrier(getfield(CompiledFixture.Backend, :encode)))
end
@testitem "guarded" begin
    CompiledFixture.guarded(1)
end
@testitem "reads rows" begin
    "helpers.jl"
end
@testitem "sorted" begin
    CompiledFixture.sort_rows()
end
@testitem "registered" begin
    CompiledFixture.dispatch()
end
@testitem "chosen" begin
    CompiledFixture.run_chosen(1)
end
@testitem "left" begin
    CompiledFixture.Left.read_default()
end
@testitem "right" begin
    CompiledFixture.Right.read_default()
end
@testitem "handled" begin
    CompiledFixture.handled(1)
end
@testitem "both" begin
    CompiledFixture.both()
end
@testitem "failed" begin
    error()
end
"""

const HELPERS = """
run_case() = CompiledFixture.only_in_helper()
read(joinpath(@__DIR__, "rows.csv"), String)
read_mode() = read(joinpath(@__DIR__, "..", "data", "mode.txt"), String)
"""

"""A script that the shared setup includes."""
const STEPS = """
first_step() = 1
const FIRST = first_step()
const SEEDS = Int[]
seed_script!() = push!(SEEDS, 1)
seed_script!()
run_steps() = 2
abspath(PROGRAM_FILE) == @__FILE__() && run_steps()
if abspath(PROGRAM_FILE) == @__FILE__
    run_steps()
end
"""

"Every test item of a file as a function in a module of its own, with the file's shared setups in `Main`."
function item_bodies(path::AbstractString)::Dict{String, Function}
    bodies = Dict{String, Function}()
    for call in filter(Base.Fix2(Meta.isexpr, :macrocall), Meta.parseall(read(path, String); filename = path).args)
        if first(call.args) == Symbol("@testsetup")
            Core.eval(Main, last(call.args))
        else
            home = Module(:Item)
            Core.eval(home, :(using CompiledFixture))
            Core.eval(home, :(using Main: Shared))
            Core.eval(home, Expr(:function, :(body()), last(call.args)))
            bodies[call.args[3]] = Base.invokelatest(getglobal, home, :body)
        end
    end
    return bodies
end

@testset "a map from the code that a run of the suite compiled" begin
    server_world = Base.get_world_counter()
    root = mktempdir()
    git_run(root, "init", "-q")
    workload = "f0000000-0000-4000-8000-000000000004"
    write_file(root, "Project.toml", "name = \"CompiledFixture\"\nuuid = \"f0000000-0000-4000-8000-000000000003\"\n[deps]\nWorkloadFixture = \"$workload\"\n")
    write_file(root, "Manifest.toml", "manifest_format = \"2.0\"\n[[deps.WorkloadFixture]]\npath = \"WorkloadFixture\"\nuuid = \"$workload\"\nversion = \"0.1.0\"\n")
    write_file(root, "WorkloadFixture/Project.toml", "name = \"WorkloadFixture\"\nuuid = \"$workload\"\nversion = \"0.1.0\"\n")
    write_file(root, "WorkloadFixture/src/WorkloadFixture.jl", "module WorkloadFixture\nmacro compile_workload(body)\n    return nothing\nend\nend\n")
    write_file(root, "src/CompiledFixture.jl", COMPILED_PACKAGE)
    write_file(root, "test/items.jl", COMPILED_ITEMS)
    write_file(root, "test/helpers.jl", HELPERS)
    write_file(root, "test/runtests.jl", "foreach(include, [\"items.jl\", \"limits.jl\"])\nENV[\"TOLERANCE\"] = read(\"../data/tolerance.txt\", String)\n")
    write_file(root, "data/tolerance.txt", "1e-6")
    write_file(root, "test/limits.jl", "const LIMIT = 10\n")
    write_file(root, "test/bounds.jl", "const BOUND = 10\n")
    write_file(root, "test/steps.jl", STEPS)
    write_file(root, "test/rows.csv", "1,2")
    write_file(root, "data/mode.txt", "fast")
    write_file(root, ".gitignore", "maps/\n")
    git_run(root, "add", "-A")
    git_run(root, "commit", "-q", "-m", "base")
    pushfirst!(LOAD_PATH, root)
    package = Base.require(Base.PkgId(Base.UUID("f0000000-0000-4000-8000-000000000003"), "CompiledFixture"))
    bodies = Base.invokelatest(item_bodies, joinpath(root, "test/items.jl"))
    popfirst!(LOAD_PATH)
    Core.eval(Main, :(const CompiledFixture = $package))
    Base.include(Main, joinpath(root, "test/helpers.jl"))
    delete!(bodies, "failed")
    options = (;
        package, setups = [Base.invokelatest(getglobal, Main, :Shared)], milliseconds = Dict("plain" => 5), tests = "test", sources = ["./src"], runner = "test/runtests.jl",
        project = ".", commit = "HEAD", world = Base.get_world_counter(),
    )
    # A server that started before the suite builds the map: its world holds none of the suite's modules.
    build(chosen::AbstractDict{<:AbstractString, <:Function})::Nothing =
        Base.invoke_in_world(server_world, Fallout.CompiledMap.build, root, "maps/map.toml", chosen; options...)
    @test !hasmethod(Fallout.CompiledMap.build, Tuple{String, String, Dict{String, Function}}, (:absent_option,))
    @test_throws "has not run" build(bodies)
    foreach(Base.invokelatest, values(bodies))
    # Replace a method after the body that calls it: its old edges must count.
    Core.eval(package, :(helper() = 7))
    Core.eval(package, :(Base.isless(left::Row, right::Row) = left.rank > right.rank))
    @test_throws "no testset in test is called absent" build(Dict("absent" => bodies["plain"]))
    # Only the helper file names the data.
    write_file(root, "data/mode.txt", "slow")
    @test_throws "in data/mode.txt" build(bodies)
    write_file(root, "data/mode.txt", "fast")
    build(bodies)

    # A relative path starts at the root, as `select` reads it.
    map = read_map(joinpath(root, "maps", "map.toml"))
    reach(name::AbstractString)::Set{String} = get(map.testsets[name].functions, "src/CompiledFixture.jl", Set{String}())
    # Every testset runs after what the package and its inner modules run as they load.
    first_run = Set(["__init__()", "initialize!()", "count_up!()", "register_defaults!()", "static_call!()", "register!()", "expanded_call!()", "discarded_call!()", "assigned_call!()", "precompile()", "run_beside!()"])
    @test all(issubset(first_run, reach(name)) for (name, coverage) in map.testsets if coverage.status == "ok")
    @test setdiff(reach("plain"), first_run) == Set(["plain(x)", "nested(x)"])
    @test map.testsets["plain"].ms == 5
    @test map.commit == strip(git_run(root, "rev-parse", "HEAD"))
    @test "keyed(x;scale=2)" in reach("keyed")
    @test issubset(["in_task()", "task_body()"], reach("task"))
    @test issubset(["apply(f,x)", "stored(x)"], reach("stored"))
    @test "(adder::Adder)(x)" in reach("callable")
    @test !("(adder::Adder)(x)" in reach("stored"))
    @test issubset(["run_all(xs,f::F)where{F}", "callback(x)"], reach("closure"))
    @test issubset(["plain(x)", "eager()", "seed_fixture!()", "nested_seed!()", "nested_ready()"], reach("setup"))
    @test isdisjoint(["seed_fixture!()", "nested_seed!()", "nested_ready()"], reach("plain"))
    # A setup runs the calls of its scripts as it loads, but not the one that runs a script as a program.
    steps(name::AbstractString)::Set{String} = get(map.testsets[name].functions, "test/steps.jl", Set{String}())
    @test (steps("setup"), steps("setup step"), steps("plain")) == (Set(["seed_script!()"]), Set(["first_step()", "seed_script!()"]), Set{String}())
    @test issubset(["from_rules()", "make_rule()"], reach("loaded"))
    @test issubset(["from_table(x)", "stored(x)"], reach("table"))
    @test "only_through_setup()" in reach("setup by name") && !("only_through_setup()" in reach("setup"))
    @test "decode()" in reach("inner module") && !("decode()" in reach("table"))
    @test "encode()" in reach("field of a module") && !("encode()" in reach("table"))
    # The helper file holds no test item, and its call leaves no edge.
    @test "only_in_helper()" in reach("helper file") && !("only_in_helper()" in reach("table"))
    @test !("eager()" in reach("plain"))
    @test "make_deep()" in reach("nested module")
    @test "make_deep()" in reach("named module")
    @test all(issubset(["few()", "same()"], reach(name)) for name in ("equal constants", "renamed constant"))
    @test isdisjoint(["few()", "same()"], reach("plain"))
    @test "default_handler()" in reach("registered")
    @test !("default_handler()" in reach("table"))
    @test "helper()" in reach("replaced")
    @test any(startswith("Base.isless("), reach("sorted"))
    # Another testset compiled the method, but for another type of the callable.
    @test all("(tagged::Tagged)(x)" in reach(name) for name in ("tagged here", "tagged elsewhere"))
    let path = "src/CompiledFixture.jl", CompiledMap = Fallout.CompiledMap
        items = Fallout.source_items(COMPILED_PACKAGE, path)
        definitions = Fallout.StaticMap.function_definitions(items, path, true)
        code = Base.invokelatest(CompiledMap.Code, package, Module[], [Fallout.Located(path, item) for item in items], Fallout.StaticMap.placements_of(root, definitions), Base.get_world_counter())
        index, graph, queue = CompiledMap.MethodIndex(code), CompiledMap.CodeGraph(IdDict{Any, Int}(), CompiledMap.Node[]), Any[]
        function methods_reached(name::Symbol)::Int
            tagged = typeof(Base.invokelatest(getglobal, package, name))
            node = graph.nodes[CompiledMap.node_number!(graph, queue, tagged)]
            CompiledMap.connect!(graph, queue, node, tagged, code, index)
            return count(target -> target isa Method && graph.numbers[target] in node.edges, keys(graph.numbers))
        end
        @test methods_reached(:TAGGED_HERE) == 0
        @test methods_reached(:TAGGED_ELSEWHERE) == 1
    end
    @test map.testsets["repeated"].status == "no-coverage"
    # A branch that this machine did not take counts, with what it calls in turn.
    @test isempty(collect(Base.specializations(only(methods(Base.invokelatest(getglobal, package, :other_box))))))
    @test issubset(["this_box(x)", "other_box(x)", "deeper(x)"], reach("branch"))
    # A definition, a precompile statement and a docstring call nothing as the package loads.
    @test isdisjoint(["only_named()", "only_compiled(x::Int)", "documented()"], reach("plain"))
    @test "choose_handler()" in reach("chosen")
    # Both modules have a `prepare` and a `DEFAULT`; only one calls the first to make the second.
    @test !("prepare()" in reach("left"))
    @test "prepare()" in reach("right")
    @test "(handler::Handler)(x)" in reach("handled")
    @test !("(handler::Handler)(x)" in reach("plain"))
    # The call with an edge does not hide the other one, which Julia looks up as it runs.
    overloads = Base.invokelatest(getglobal, package, :overloaded)
    both = Base.method_instance(Base.invokelatest(getglobal, package, :both), ())
    edges = [target.def.sig for target in Fallout.compiled_callees(both, Base.get_world_counter()) if target.def isa Method]
    @test Tuple{typeof(overloads), Int} in edges && !(Tuple{typeof(overloads), String} in edges)
    @test "overloaded(x::String)" in reach("both")
    # No function of the source holds `macro_made`, so the map names the macro that wrote it.
    @test issubset(reach("made"), first_run)
    @test "made" in map.testsets["made"].names
    # The build runs no macro of the package again.
    @test Base.invokelatest(getglobal, package, :EXPANSIONS)[] == 1
    @test map.testsets["failed"].status == "no-coverage"
    @test !any("unused(x)" in reach(name) for name in keys(map.testsets))

    @test_throws "no shard to merge" Fallout.merge_maps(joinpath(root, "maps", "merged.toml"), [joinpath(root, "maps", "map.toml")])

    source = read(joinpath(root, "src/CompiledFixture.jl"), String)
    write_file(root, "src/CompiledFixture.jl", replace(source, "task_body() = 7" => "task_body() = 8"))
    @test names_in(select_testsets(root, map, map.commit, "")) == ["failed", "repeated", "task"]
    write_file(root, "src/CompiledFixture.jl", replace(source, "overloaded(x::String) = 2" => "overloaded(x::String) = 5"))
    @test names_in(select_testsets(root, map, map.commit, "")) == ["both", "failed", "repeated"]
    write_file(root, "src/CompiledFixture.jl", source)
    @test map.sources == ["src"] && map.scripts == ["test/helpers.jl", "test/steps.jl"]
    write_file(root, "test/helpers.jl", replace(HELPERS, "only_in_helper()" => "only_in_helper() + 1"))
    @test names_in(select_testsets(root, map, map.commit, "")) == ["failed", "helper file", "reads rows", "repeated"]
    selector = Fallout.EditSelector(root; map = "maps/map.toml", build = false)
    @test_throws "is not a source file of the map" Fallout.select_edit(selector, "test/helpers.jl", HELPERS)
    # A deleted script leaves the check of the other files whole.
    rm(joinpath(root, "test/helpers.jl"))
    write_file(root, "data/mode.txt", "slow")
    @test_throws "only a process that has run the suite" Fallout.refresh_map(root, map.commit; map = "maps/map.toml")
    write_file(root, "data/mode.txt", "fast")
    write_file(root, "test/helpers.jl", HELPERS)
    for (before, after, chosen) in (("first_step() = 1", "first_step() = 3", ["failed", "repeated", "setup step"]), ("run_steps() = 2", "run_steps() = 3", ["failed", "repeated"]), ("push!(SEEDS, 1)", "push!(SEEDS, 2)", ["failed", "repeated", "setup", "setup bound", "setup by name", "setup step"]))
        write_file(root, "test/steps.jl", replace(STEPS, before => after))
        @test names_in(select_testsets(root, map, map.commit, "")) == chosen
    end
    write_file(root, "test/steps.jl", STEPS)
    # No method leads to a file of constants: the setup or the runner that includes it names it.
    write_file(root, "test/bounds.jl", "const BOUND = 11\n")
    @test issubset(["setup", "setup bound", "setup by name"], names_in(select_testsets(root, map, map.commit, "")))
    write_file(root, "test/bounds.jl", "const BOUND = 10\n")
    for (file, before, after) in (("test/limits.jl", "const LIMIT = 10\n", "const LIMIT = 11\n"), ("data/tolerance.txt", "1e-6", "1e-3"))
        write_file(root, file, after)
        @test select_testsets(root, map, map.commit, "").full == ["$file changed: the runner names it"]
        @test_throws "the working tree differs from commit" build(bodies)
        write_file(root, file, before)
    end
    # The testset names the script, which names the data.
    write_file(root, "test/rows.csv", "3,4")
    # The runner lists the test file, which does not make the data the runner's own.
    rows = select_testsets(root, map, map.commit, "")
    @test isempty(rows.full) && "reads rows" in names_in(rows) && !("plain" in names_in(rows))
    write_file(root, "test/rows.csv", "1,2")
    # Only a precompile workload runs this macro and this function.
    for edit in ("only_precompiled() = 1" => "only_precompiled() = 2", ":(only_precompiled())" => ":(only_precompiled(); 1)")
        write_file(root, "src/CompiledFixture.jl", replace(source, edit))
        @test names_in(select_testsets(root, map, map.commit, "")) == ["failed", "repeated"]
    end
    write_file(root, "src/CompiledFixture.jl", replace(source, "nested_seed!() = (DEFAULTS[] += 1)" => "nested_seed!() = (DEFAULTS[] += 2)"))
    @test names_in(select_testsets(root, map, map.commit, "")) == ["failed", "repeated", "setup", "setup bound", "setup by name", "setup step"]
    write_file(root, "src/CompiledFixture.jl", replace(source, "left.rank < right.rank" => "left.rank <= right.rank"))
    order_edit = names_in(select_testsets(root, map, map.commit, ""))
    @test "sorted" in order_edit && !("plain" in order_edit)
    write_file(root, "src/CompiledFixture.jl", replace(source, "register!() = nothing" => "register!() = 1"))
    @test length(names_in(select_testsets(root, map, map.commit, ""))) == length(map.testsets)
    write_file(root, "src/CompiledFixture.jl", replace(source, ":(\$name() = 3)" => ":(\$name() = 4)"))
    macro_edit = select_testsets(root, map, map.commit, "")
    @test length(names_in(macro_edit)) == length(map.testsets)
    @test ("made" => "runs a method that a statement naming `made` wrote") in macro_edit.reasons
    write_file(root, "src/CompiledFixture.jl", replace(source, ":(expanded_call!())" => ":(expanded_call!(); 1)"))
    @test length(names_in(select_testsets(root, map, map.commit, ""))) == length(map.testsets)
    @test_throws "differs from commit" build(bodies)
    @test_throws "only a process that has run the suite" Fallout.refresh_map(root, map.commit; map = "maps/map.toml")
end

@testset "a compiled method is found in its tracked file" begin
    root = realpath(mktempdir())
    write_file(root, "pkg/src/a.jl", "f(x) = x\n")
    definition = Fallout.StaticMap.Definition("pkg/src/a.jl", "f(x)", 1, 1, true, "")
    placements = Fallout.StaticMap.placements_of(root, [definition])
    items = [Fallout.Located("pkg/src/a.jl", item) for item in Fallout.source_items("f(x) = x\n", "pkg/src/a.jl")]
    code = Fallout.CompiledMap.Code(Fallout, Module[], items, placements, Base.get_world_counter())
    tracked_file = Fallout.CompiledMap.tracked_file
    @test tracked_file(code, joinpath(root, "pkg/src/a.jl")) == "pkg/src/a.jl"
    # An image names the checkout that it was built from.
    @test tracked_file(code, "/elsewhere/pkg/src/a.jl") == "pkg/src/a.jl"
    @test tracked_file(code, "/elsewhere/other/src/a.jl") == ""
    @test Fallout.CompiledMap.in_code(code, Main)
    @test !Fallout.CompiledMap.in_code(code, Base)

    # A line that Revise moved comes from CodeTracking. Any other method stands where Julia loaded it.
    tracker = Module(:Tracker)
    Core.eval(tracker, :(MethodInfoKey(method::Method) = method.sig))
    moved, failed, unlisted = (only(methods(name)) for name in (Fallout.ranges_text, Fallout.slashed, Fallout.quoted))
    Core.eval(tracker, :(method_info = $(Dict{Type, Any}(moved.sig => [(LineNumberNode(3, "old.jl"), :()), (LineNumberNode(12, "moved.jl"), :())], failed.sig => missing))))
    method_place(tracker, method) = Base.invokelatest(Fallout.CompiledMap.method_place, tracker, method)
    @test method_place(tracker, moved) == (; file = "moved.jl", line = 12)
    for method in (failed, unlisted)
        @test method_place(tracker, method) == method_place(nothing, method) == (; file = String(method.file), line = Int(method.line))
    end
end

@testset "a documented function is found at each line that Julia can give it" begin
    root = realpath(mktempdir())
    text = """
    \"\"\"Two
    lines.\"\"\"
    @noinline behind_macro(x) = x
    \"\"\"One line.\"\"\"
    plain(x) = x
    # A comment.

    \"\"\"Before a block.\"\"\"
    @inline function block(x)
        return x
    end
    bare(x) = x
    """
    write_file(root, "documented.jl", text)
    items = Fallout.source_items(text, "documented.jl")
    definitions = Fallout.StaticMap.function_definitions(items, "documented.jl", true)
    code = Fallout.CompiledMap.Code(Fallout, Module[], [Fallout.Located("documented.jl", item) for item in items], Fallout.StaticMap.placements_of(root, definitions), Base.get_world_counter())
    home = Module(:Documented)
    Base.include(home, joinpath(root, "documented.jl"))
    for name in (:behind_macro, :plain, :block, :bare)
        method = only(methods(Base.invokelatest(getglobal, home, name)))
        number = Fallout.CompiledMap.definition_number(code, method)
        @test number > 0 && definitions[number].header == "$name(x)"
    end
    @test [count(item -> Fallout.holds_line(item, line), items) for line in 1:12] == [1, 1, 1, 1, 1, 0, 0, 1, 1, 1, 1, 1]
end

@testset "callable types are read from every form a signature takes" begin
    CompiledMap = Fallout.CompiledMap
    @test CompiledMap.constructor_type(Integer) == Type{Integer}
    @test isempty(CompiledMap.callable_names(F where {F}))
    @test first(CompiledMap.callable_names(Type{Int})) === Int.name
    seen = Base.IdSet{Any}()
    CompiledMap.inner_types!(seen, Tuple{Union{Int, Vector{Symbol}}, Vararg{Float64}})
    @test issubset([Int, Vector{Symbol}, Symbol, Float64], seen)
    found = Base.IdSet{Any}()
    code = CompiledMap.Code(Fallout, Module[], Fallout.Located[], Fallout.StaticMap.placements_of(pwd(), Fallout.StaticMap.Definition[]), Base.get_world_counter())
    foreach(part -> CompiledMap.mention!(found, code, part), (QuoteNode(:git), QuoteNode(sin), Core.GotoIfNot(GlobalRef(Base, :cos), 1), Core.ReturnNode(GlobalRef(Core, :Int)), Core.ReturnNode(), GlobalRef(Core, :isa), GlobalRef(Fallout, :absent), 1))
    # A type stands for its constructors and for calls of its values.
    @test found == Base.IdSet{Any}([typeof(Fallout.git), typeof(sin), typeof(cos), Int, CompiledMap.constructor_type(Int)])
end

"""A callable whose type has a parameter, so that a test can ask for many types of it."""
struct Held{T} end
(held::Held)(x) = held

@testset "a further type costs the walk no compilation" begin
    CompiledMap = Fallout.CompiledMap
    code = CompiledMap.Code(Fallout, Module[], Fallout.Located[], Fallout.StaticMap.placements_of(pwd(), Fallout.StaticMap.Definition[]), Base.get_world_counter())
    index, method = CompiledMap.MethodIndex(code), only(methods(Held{Int}()))
    index.named[Base.unwrap_unionall(Held).name] = [(; callable = CompiledMap.called_type(method.sig), method)]
    for (wrapper, callable) in ((Held, true), (Set, false))
        asked = [@timed CompiledMap.is_callable(index, wrapper{key}) for key in (Int8, Int16, Int32, Int64)]
        @test all(answer -> answer.value == callable, asked)
        # Julia counts the compiling of all tasks, so one quiet answer shows that a type needs none.
        @test any(answer -> answer.compile_time == 0, asked)
    end
    @test CompiledMap.methods_of(index, Held{Int8}) == [method]
    @test CompiledMap.methods_of(index, Set{Int8}) === nothing
end

@testset "an interrupt ends the walk" begin
    CompiledMap = Fallout.CompiledMap
    code = CompiledMap.Code(Fallout, Module[], Fallout.Located[], Fallout.StaticMap.placements_of(pwd(), Fallout.StaticMap.Definition[]), Base.get_world_counter())
    graph, queue = CompiledMap.CodeGraph(IdDict{Any, Int}(), CompiledMap.Node[]), Any[]
    foreach(type -> CompiledMap.node_number!(graph, queue, type), (typeof(sin), typeof(cos)))
    index = CompiledMap.MethodIndex(code)
    # Both tasks share this thread, so the walk stands at its first yield when this one goes on.
    walk = @async CompiledMap.follow!(graph, queue, code, index)
    yield()
    yielded = !istaskdone(walk)
    @test yielded
    if yielded
        schedule(walk, InterruptException(); error = true)
        @test_throws TaskFailedException wait(walk)
        @test walk.result isa InterruptException
        @test length(queue) == 1
    end
end

@testset "code that runs as a module loads is read in its own module" begin
    CompiledMap = Fallout.CompiledMap
    text = """
    module Outer
    @testmodule Shared begin
        const READY = prepare()
        module Seed
        const SEEDED = prepare()
        end
    end
    module Inner
    const LIMIT = 1
    end
    struct Plain end
    using Test
    end
    """
    items = Fallout.source_items(text, "a.jl")
    loaded = CompiledMap.load_items([Fallout.Located("a.jl", item) for item in items])
    @test "prepare" in only(filter(item -> "READY" in item.keys, loaded[:Shared])).mentions
    @test !haskey(loaded, :Plain) && !haskey(loaded, :Test)
    # A runner can put the setup in a module of any name; a plain module stands where its file says.
    @test CompiledMap.stands_in(only(loaded[:READY]), ["Main", "Container", "Shared"])
    @test !CompiledMap.stands_in(only(loaded[:READY]), ["Main", "Container"])
    @test CompiledMap.stands_in(only(loaded[:SEEDED]), ["Main", "Container", "Shared", "Seed"])
    @test !CompiledMap.stands_in(only(loaded[:SEEDED]), ["Main", "Container", "Shared"])
    @test CompiledMap.stands_in(only(loaded[:LIMIT]), ["Outer", "Inner"])
    @test !CompiledMap.stands_in(only(loaded[:LIMIT]), ["Outer", "Other"])
end

"""Modules that export an equal constant; `Both` uses two of them."""
module EqualConstants
    module First
        export LIMIT, ONLY
        const LIMIT = 3
        const ONLY = 4
    end
    module Second
        export LIMIT
        const LIMIT = 3
    end
    module Passing
        using ..First
        export LIMIT
    end
    module Both
        using ..First, ..Second
        own() = 1
    end
    module Through
        import ..Both: LIMIT as RENAMED
    end
    module OneSource
        using ..First, ..Passing
    end
end

@testset "a setup without a script runs no script's calls" begin
    code = Fallout.CompiledMap.Code(Fallout, Module[], Fallout.Located[], Fallout.StaticMap.placements_of(pwd(), Fallout.StaticMap.Definition[]), Base.get_world_counter())
    @test isempty(Fallout.CompiledMap.setup_calls(code, Module(:Bare)))
end

@testset "only the question whether a file is the program marks a script's main call" begin
    asks(text::AbstractString)::Bool = Fallout.CompiledMap.asks_program(Meta.parse(text))
    @test all(asks, ("abspath(PROGRAM_FILE) == @__FILE__", "@__FILE__() == PROGRAM_FILE", "abspath(PROGRAM_FILE) == (@__FILE__)"))
    @test !any(asks, ("true", "READY", "abspath(PROGRAM_FILE) != @__FILE__", "PROGRAM_FILE == \"a.jl\"", "file == @__FILE__", "isempty(ARGS)"))
end

@testset "a constant that several modules export has an assignment in each" begin
    (; First, Second, Both, Through, OneSource) = EqualConstants
    assigned(home, name) = Set(Fallout.CompiledMap.assignments(home, name))
    both = Set([(; owner = First, name = :LIMIT), (; owner = Second, name = :LIMIT)])
    @test Both.LIMIT == 3
    @test_throws "multiple modules" Base.binding_module(Both, :LIMIT)
    @test assigned(Both, :LIMIT) == both
    @test assigned(Through, :RENAMED) == both
    @test assigned(OneSource, :LIMIT) == Set([(; owner = First, name = :LIMIT)])
    @test assigned(Both, :ONLY) == Set([(; owner = First, name = :ONLY)])
    @test assigned(Both, :own) == Set([(; owner = Both, name = :own)])
end
