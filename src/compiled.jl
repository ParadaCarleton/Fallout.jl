"""
Builds a map from the code that a test run compiled: a process that has run a suite holds, for
each testset, the compiled code of everything the testset called, with the edges that Julia
keeps to invalidate it. The walk follows those edges, so a map costs no coverage run.
"""
module CompiledMap

import ..Fallout
import ..StaticMap
using Dates: Dates
using TOML: TOML

"""CodeTracking's id. When it is loaded, Revise may have moved a method since Julia recorded its line."""
const CODE_TRACKING = Base.PkgId(Base.UUID("da1fd8a2-8d9e-5ec2-8556-3022fb5608a2"), "CodeTracking")

"""The current file and line of `method`, from CodeTracking when `tracker` holds it."""
method_place(::Nothing, method::Method)::Tuple{String, Int} = (String(method.file), Int(method.line))
function method_place(tracker::Module, method::Method)::Tuple{String, Int}
    file, line = Base.invokelatest(getglobal(tracker, :whereis), method)
    return (String(file), Int(line))
end

"""
The code whose reach a map records: the package under test with its extensions, and every module
that is no loaded package (the tests, and the scripts they include). `setups` are the modules of
the shared test setups. `loaded` holds, for each name that code at the top level of a file
assigns, the identifiers in that code: it runs as its module loads, which leaves no edge.
`found` keeps each method's `Definition` number: 0 outside the tracked files, -1 for one that no
function of its file holds.
"""
struct Code
    package::Module
    modules::Vector{Module}
    setups::Vector{Module}
    loaded::Dict{Symbol, Set{String}}
    placements::StaticMap.Placements
    tracker::Union{Nothing, Module}
    found::IdDict{Method, Int}
end

function Code(
        package::Module, setups::AbstractVector{Module}, items::AbstractVector{Fallout.Located},
        placements::StaticMap.Placements,
    )::Code
    loaded = Dict{Symbol, Set{String}}()
    for located in items
        if located.item.kind == :binding
            for name in located.item.keys
                union!(get!(Set{String}, loaded, Symbol(name)), located.item.mentions)
            end
        end
    end
    return Code(package, package_modules(package), setups, loaded, placements, get(Base.loaded_modules, CODE_TRACKING, nothing), IdDict{Method, Int}())
end

"""The package and its loaded extensions. Julia derives an extension's id from the id of its package."""
function package_modules(package::Module)::Vector{Module}
    parent = Base.PkgId(package)
    extensions = [
        loaded for (id, loaded) in Base.loaded_modules
            if parent.uuid !== nothing && id.uuid == Base.uuid5(parent.uuid, id.name)
    ]
    return vcat(package, extensions)
end

"""Whether the map follows the code of `candidate`."""
function in_code(code::Code, candidate::Module)::Bool
    root = Base.moduleroot(candidate)
    return root in code.modules || root === Main || !(Base.PkgId(root) in keys(Base.loaded_modules))
end

"""
    tracked_file(code, file)

The tracked file that a method's `file` is. An image can hold the path of another checkout, where
it was built, so a path outside the root counts as the tracked file whose path it ends with.
"""
function tracked_file(code::Code, file::AbstractString)::String
    files = code.placements.files
    if isfile(file)
        path = Fallout.slashed(relpath(realpath(file), code.placements.root))
        if haskey(files, path)
            return path
        end
    end
    parts = split(Fallout.slashed(file), '/')
    endings = (join(parts[start:end], '/') for start in eachindex(parts))
    return something(Iterators.peel(Iterators.filter(in(keys(files)), endings)), ("",))[1]
end

"""The number of the definition that `method` is; see `Code`."""
function definition_number(code::Code, method::Method)::Int
    return get!(code.found, method) do
        if !in_code(code, method.module)
            return 0
        end
        file, line = method_place(code.tracker, method)
        path = tracked_file(code, file)
        if isempty(path)
            return 0
        end
        return StaticMap.place_at(code.placements.files[path], line)
    end
end

# ---------------------------------------------------------------------------------------
# Callables: the types of functions, closures and constructors
# ---------------------------------------------------------------------------------------

"""The place of the callable in a signature's parameters: third in the method that takes keywords."""
function callable_place(parameters::Core.SimpleVector)::Int
    if parameters[1] === typeof(Core.kwcall) && length(parameters) > 2
        return 3
    end
    return 1
end

"""The type of the callable that signature `signature` calls, keywords or not."""
function called_type(@nospecialize(signature::Type))::Any
    parameters = Base.unwrap_unionall(signature).parameters
    return Base.rewrap_unionall(Base.unwrapva(parameters[callable_place(parameters)]), signature)
end

"""The type that calls of `type`'s constructors have. An abstract type stands for its own alone, not for its subtypes'."""
function constructor_type(@nospecialize(type::Type))::Type
    if isabstracttype(type)
        return Type{type}
    end
    return Type{<:type}
end

"""A callable's type with every parameter free, as `mentions` gives it."""
function free_type(@nospecialize(type::Any))::Any
    body = Base.unwrap_unionall(type)
    if body isa TypeVar
        return free_type(body.ub)
    end
    if Base.isType(body)
        built = Base.unwrap_unionall(first(body.parameters))
        return built isa DataType ? constructor_type(built.name.wrapper) : type
    end
    return body isa DataType ? body.name.wrapper : type
end

"""The names under which a method of callables of type `type` can stand: its own and those of the types above it."""
function callable_names(@nospecialize(type::Any))::Vector{Core.TypeName}
    inner = Base.unwrap_unionall(type)
    if Base.isType(inner)
        inner = Base.unwrap_unionall(first(inner.parameters))
    end
    if inner isa TypeVar
        inner = Base.unwrap_unionall(inner.ub)
    end
    names = Core.TypeName[]
    while inner isa DataType && inner !== Any
        push!(names, inner.name)
        inner = Base.unwrap_unionall(supertype(inner))
    end
    return names
end

"""
The tracked methods by the name of their callable's type. `general` holds those whose callable has
no single name (`(f::F)(x) where F`). One index costs one visit of Julia's method table; a search
of the table for each callable costs a visit each.
"""
struct MethodIndex
    named::IdDict{Core.TypeName, Vector{Pair{Any, Method}}}
    general::Vector{Pair{Any, Method}}
end

function MethodIndex(code::Code)::MethodIndex
    index = MethodIndex(IdDict{Core.TypeName, Vector{Pair{Any, Method}}}(), Pair{Any, Method}[])
    Base.visit(Core.methodtable) do method::Method
        if definition_number(code, method) != 0
            callable = called_type(method.sig)
            names = callable_names(callable)
            place = isempty(names) ? index.general : get!(Vector{Pair{Any, Method}}, index.named, first(names))
            push!(place, callable => method)
        end
        return nothing
    end
    return index
end

"""The tracked methods of callables of type `type`, those that take their keywords included."""
function methods_of(index::MethodIndex, @nospecialize(type::Any))::Vector{Method}
    lists = [index.general]
    append!(lists, [index.named[name] for name in callable_names(type) if haskey(index.named, name)])
    return Method[method for listed in lists for (callable, method) in listed if typeintersect(callable, type) !== Union{}]
end

"""
    inner_types!(seen, type)

Add every data type inside `type` to `seen`: itself, its parameters, and what a closure captures.
"""
function inner_types!(seen::Base.IdSet{Any}, @nospecialize(type::Any))::Nothing
    body = Base.unwrap_unionall(type)
    if body isa Union
        inner_types!(seen, body.a)
        inner_types!(seen, body.b)
    elseif body isa Core.TypeofVararg
        inner_types!(seen, Base.unwrapva(body))
    elseif body isa DataType && !(body in seen)
        push!(seen, body)
        foreach(inner -> inner_types!(seen, inner), body.parameters)
        if body <: Function && isconcretetype(body)
            foreach(inner -> inner_types!(seen, inner), fieldtypes(body))
        end
    end
    return nothing
end

"""
    mentions(method, code)

The callable types that the source of `method` names. `Package.name` lowers to a quoted name, so a
quoted name counts when the package defines it. A name assigned as a module loads stands for the
callables that its assignment names (`load_mentions!`).
"""
function mentions(method::Method, code::Code)::Base.IdSet{Any}
    found = Base.IdSet{Any}()
    if isdefined(method, :source) && method.source !== nothing
        foreach(part -> mention!(found, code, part), Base.uncompressed_ir(method).code)
    end
    return found
end

"""Add the callable types that `part` of a method's lowered code names to `found`."""
function mention!(found::Base.IdSet{Any}, code::Code, part::Expr)::Nothing
    return foreach(argument -> mention!(found, code, argument), part.args)
end
function mention!(found::Base.IdSet{Any}, code::Code, part::GlobalRef)::Nothing
    if isdefined(part.mod, part.name)
        named = getglobal(part.mod, part.name)
        mention_callable!(found, named)
        if !(named isa Union{Function, Type, Module}) && in_code(code, part.mod)
            load_mentions!(found, code, part.name)
        end
    end
    return nothing
end

"""
    load_mentions!(found, code, name)

Add the callable types named by the code that assigns `name` as a module loads, through the
other names of that kind that it uses.
"""
function load_mentions!(found::Base.IdSet{Any}, code::Code, name::Symbol)::Nothing
    seen, queue = Set{Symbol}([name]), [name]
    while !isempty(queue)
        for identifier in Symbol.(get(Set{String}, code.loaded, pop!(queue)))
            for home in Iterators.filter(home -> isdefined(home, identifier), vcat(code.modules, code.setups))
                mention_callable!(found, getglobal(home, identifier))
            end
            if haskey(code.loaded, identifier) && !(identifier in seen)
                push!(seen, identifier)
                push!(queue, identifier)
            end
        end
    end
    return nothing
end
function mention!(found::Base.IdSet{Any}, code::Code, part::QuoteNode)::Nothing
    if part.value isa Symbol
        return mention!(found, code, GlobalRef(code.package, part.value))
    end
    return mention_callable!(found, part.value)
end
function mention!(found::Base.IdSet{Any}, code::Code, part::Core.ReturnNode)::Nothing
    return isdefined(part, :val) ? mention!(found, code, part.val) : nothing
end
mention!(found::Base.IdSet{Any}, code::Code, part::Core.GotoIfNot)::Nothing = mention!(found, code, part.cond)
mention!(::Base.IdSet{Any}, ::Code, @nospecialize(::Any))::Nothing = nothing

"""Add the type of `callable`, when it is one. A closure's type stands for calls of the closure, any other type for its constructors."""
function mention_callable!(found::Base.IdSet{Any}, callable::Function)::Nothing
    if !(callable isa Union{Core.Builtin, Core.IntrinsicFunction})
        push!(found, typeof(callable))
    end
    return nothing
end
function mention_callable!(found::Base.IdSet{Any}, @nospecialize(callable::Type))::Nothing
    body = Base.unwrap_unionall(callable)
    if body isa DataType
        built = body.name.wrapper
        push!(found, built <: Function && built !== Function ? built : constructor_type(built))
    end
    return nothing
end
mention_callable!(::Base.IdSet{Any}, @nospecialize(::Any))::Nothing = nothing

# ---------------------------------------------------------------------------------------
# The graph of compiled code
# ---------------------------------------------------------------------------------------

"""
One node of the graph: a compiled method instance, or a callable type (`callable`).
`edges` are the instances that Julia recorded calls to; a callable type's are the compiled tracked
methods of it. `links` are callable types: those in an instance's signature, since a spawned task
or a stored function leaves no edge to its call, and those its source names without an edge, since
Julia looks such a call up as it runs. `needs` holds the names of the function types in an
instance's signature, and `makes` those its source names or creates: a run can make a call through
a callable type only once it has each function the call `needs`.
"""
mutable struct Node
    callable::Bool
    definition::Int
    edges::Vector{Int}
    links::Vector{Int}
    needs::Vector{Core.TypeName}
    makes::Vector{Core.TypeName}
end

"""The compiled code that some method instances reach, with the number of each node."""
struct CodeGraph
    numbers::IdDict{Any, Int}
    nodes::Vector{Node}
end

"""The number of `target`'s node; a new one waits in `queue` for its edges."""
function node_number!(graph::CodeGraph, queue::Vector{Any}, @nospecialize(target::Any))::Int
    return get!(graph.numbers, target) do
        push!(queue, target)
        push!(graph.nodes, Node(!(target isa Core.MethodInstance), 0, Int[], Int[], Core.TypeName[], Core.TypeName[]))
        return length(graph.nodes)
    end
end

"""
    CodeGraph(starts, code)

The graph of what the instances `starts` reach. Each comes with the names of the shared setups
that its testset uses.
"""
function CodeGraph(starts::AbstractVector{Pair{Core.MethodInstance, Vector{Symbol}}}, code::Code)::CodeGraph
    graph, queue, index = CodeGraph(IdDict{Any, Int}(), Node[]), Any[], MethodIndex(code)
    foreach(start -> node_number!(graph, queue, first(start)), starts)
    follow!(graph, queue, code, index)
    for (start, named) in starts
        # The shared setups that a testset names ran as they loaded.
        found = Base.IdSet{Any}()
        foreach(name -> load_mentions!(found, code, name), named)
        node = graph.nodes[graph.numbers[start]]
        append!(node.links, [node_number!(graph, queue, type) for type in found])
        append!(node.makes, [described.name for described in Iterators.map(Base.unwrap_unionall, found) if described <: Function])
    end
    follow!(graph, queue, code, index)
    # A function that no source names comes from generated code or a file's top level: ask nothing of it.
    made = Base.IdSet{Core.TypeName}()
    foreach(node -> union!(made, node.makes), graph.nodes)
    foreach(node -> filter!(in(made), node.needs), graph.nodes)
    return graph
end

"""Connect the nodes that wait in `queue`, and those that they add."""
function follow!(graph::CodeGraph, queue::Vector{Any}, code::Code, index::MethodIndex)::Nothing
    while !isempty(queue)
        target = pop!(queue)
        connect!(graph, queue, graph.nodes[graph.numbers[target]], target, code, index)
    end
    return nothing
end

"""Give a callable type's node its edges: the compiled instances of the tracked methods that it can call."""
function connect!(graph::CodeGraph, queue::Vector{Any}, node::Node, @nospecialize(type::Any), ::Code, index::MethodIndex)::Nothing
    for method in methods_of(index, type)
        for instance in Base.specializations(method)
            if typeintersect(called_type(instance.specTypes), type) !== Union{}
                push!(node.edges, node_number!(graph, queue, instance))
            end
        end
    end
    return nothing
end

"""Give an instance's node its definition, edges and links."""
function connect!(graph::CodeGraph, queue::Vector{Any}, node::Node, instance::Core.MethodInstance, code::Code, ::MethodIndex)::Nothing
    method = instance.def
    if !(method isa Method)
        return nothing
    end
    node.definition = definition_number(code, method)
    types = Base.IdSet{Any}()
    inner_types!(types, instance.specTypes)
    for type in types
        if type <: Function && type !== Function
            push!(node.links, node_number!(graph, queue, type))
            push!(node.needs, type.name)
        end
    end
    targets = edge_targets(instance)
    append!(node.edges, [node_number!(graph, queue, target) for target in targets])
    if node.definition != 0 || in_code(code, method.module)
        resolved = Base.IdSet{Any}()
        foreach(target -> target.def isa Method && push!(resolved, free_type(called_type(target.def.sig))), targets)
        for type in mentions(method, code)
            described = Base.unwrap_unionall(type)
            if described <: Function
                push!(node.makes, described.name)
            end
            if !(type in resolved)
                push!(node.links, node_number!(graph, queue, type))
            end
        end
    end
    return nothing
end

"""The instances that the compiled code of `instance` has edges to. Only code that is valid now counts."""
function edge_targets(instance::Core.MethodInstance)::Vector{Core.MethodInstance}
    targets, world = Core.MethodInstance[], Base.get_world_counter()
    compiled = isdefined(instance, :cache) ? instance.cache : nothing
    while compiled !== nothing
        if compiled.max_world >= world && isdefined(compiled, :edges)
            append!(targets, Iterators.filter(target -> target isa Core.MethodInstance, Iterators.map(edge_target, compiled.edges)))
        end
        compiled = isdefined(compiled, :next) ? compiled.next : nothing
    end
    return targets
end

"""The instance that an edge leads to; any other edge (a binding, a signature) is returned as it is."""
edge_target(edge::Any)::Any = edge
edge_target(edge::Core.CodeInstance)::Any = edge_target(edge.def)
edge_target(edge::Core.ABIOverride)::Any = edge.def

"""
    reached(graph, start)

The numbers of the tracked definitions that `start` reaches through edges and links. A callable
type leads to an instance only once the code reached so far names every function it `needs`.
"""
function reached(graph::CodeGraph, start::Core.MethodInstance)::Set{Int}
    first_node = graph.numbers[start]
    seen, queue = falses(length(graph.nodes)), [first_node]
    seen[first_node] = true
    made, waiting = Base.IdSet{Core.TypeName}(), IdDict{Core.TypeName, Vector{Int}}()
    definitions = Set{Int}()
    function visit!(next::Int, gated::Bool)::Nothing
        if seen[next]
            return nothing
        end
        needs = graph.nodes[next].needs
        lacking = gated ? findfirst(!in(made), needs) : nothing
        if lacking === nothing
            seen[next] = true
            push!(queue, next)
        else
            push!(get!(Vector{Int}, waiting, needs[lacking]), next)
        end
        return nothing
    end
    while !isempty(queue)
        node = graph.nodes[pop!(queue)]
        if node.definition > 0
            push!(definitions, node.definition)
        end
        for name in node.makes
            push!(made, name)
            foreach(next -> visit!(next, true), pop!(waiting, name, Int[]))
        end
        foreach(next -> visit!(next, node.callable), node.edges)
        foreach(next -> visit!(next, false), node.links)
    end
    return definitions
end

# ---------------------------------------------------------------------------------------
# The map
# ---------------------------------------------------------------------------------------

"""
    build(root, map_path, bodies; package, setups, milliseconds, tests, sources, runner, project, commit)

Write the map of a suite that this process has run. `bodies` holds, for each testset by name, the
function without arguments that ran it, and `milliseconds` how long it took. Leave out a testset
that failed or did not run: its reach is unknown, so the map gives it the status `no-coverage`,
and `select` picks it after every Julia edit.

`package` is the loaded package under test, and `setups` are the modules of the shared test
setups. The other keywords are those of `fallout build`. The
tree must match `commit`, and the process must have loaded this tree's code.
"""
function build(
        root::AbstractString, map_path::AbstractString, bodies::AbstractDict{String, <:Function};
        package::Module, setups::AbstractVector{Module}, milliseconds::AbstractDict{String, <:Integer}, tests::AbstractString,
        sources::AbstractVector{<:AbstractString}, runner::AbstractString, project::AbstractString,
        commit::AbstractString,
    )::Nothing
    layout = Fallout.Layout(root; tests, suites = "", suite_pattern = Fallout.DEFAULT_SUITE_PATTERN)
    Fallout.require_committed(root, commit, layout, runner, sources, project)
    snapshot = Fallout.Snapshot(String(root), "")
    located = Fallout.test_items(snapshot, layout)
    names = [entry.item.name for entry in located if entry.item.kind == :testset]
    unknown = setdiff(keys(bodies), names)
    if !isempty(unknown)
        error("no testset in ", tests, " is called ", join(sort!(collect(unknown)), ", "))
    end
    source_files = Fallout.snapshot_source_files(snapshot, sources)
    files = unique(vcat(source_files, [entry.path for entry in located]))
    definitions = collect(
        StaticMap.Definition,
        Iterators.flatten((StaticMap.file_inventory(snapshot, path, path in source_files, String[]).functions for path in files)),
    )
    starts = Dict{String, Core.MethodInstance}()
    for (name, body) in bodies
        instance = Base.method_instance(body, ())
        if instance === nothing || !isdefined(instance, :cache)
            error("testset ", name, " has not run in this process")
        end
        starts[name] = instance
    end
    items = vcat(located, [Fallout.Located(path, item) for path in source_files for item in Fallout.items_at(snapshot, path, true)])
    setup_names = Set(String.(nameof.(setups)))
    used = Dict(entry.item.name => Symbol.(collect(intersect(entry.item.mentions, setup_names))) for entry in located if entry.item.kind == :testset)
    code = Code(package, setups, items, StaticMap.placements_of(root, definitions))
    graph = CodeGraph([start => used[name] for (name, start) in starts], code)
    walks = Dict(name => Threads.@spawn(reached(graph, start)) for (name, start) in starts)
    testsets = Dict{String, Any}(
        name => Dict{String, Any}(
            "status" => haskey(walks, name) ? "ok" : "no-coverage",
            "ms" => get(milliseconds, name, 0),
            "functions" => haskey(walks, name) ? StaticMap.function_positions(definitions, fetch(walks[name])) : Dict{String, Any}(),
        )
            for name in names
    )
    meta = Dict{String, Any}(
        Fallout.layout_meta(layout)...,
        "commit" => commit, "built" => string(Dates.now()), "julia" => string(VERSION), "compiled" => true,
        "runner" => runner, "project" => project, "sources" => sources,
        "environment" => Fallout.environment_digest(root, sources, project),
    )
    document = Dict{String, Any}(
        "meta" => meta, "definitions" => StaticMap.definition_headers(definitions, source_files), "testsets" => testsets,
    )
    mkpath(dirname(map_path))
    open(io -> TOML.print(io, document; sorted = true), map_path, "w")
    return nothing
end

end # module CompiledMap
