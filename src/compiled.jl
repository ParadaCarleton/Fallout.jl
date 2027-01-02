"""
Builds a map from the code that a test run compiled.
A process that has run a suite holds the compiled code of everything that each testset called.
Julia keeps the edges between compiled code to invalidate it.
The walk follows those edges, so a map costs no coverage run.
"""
module CompiledMap

import ..Fallout
import ..StaticMap
using Dates: Dates
using TOML: TOML

"""CodeTracking's id. When it is loaded, Revise may have moved a method since Julia recorded its line."""
const CODE_TRACKING = Base.PkgId(Base.UUID("da1fd8a2-8d9e-5ec2-8556-3022fb5608a2"), "CodeTracking")

"""The file and the line where a method is written."""
const Place = @NamedTuple{file::String, line::Int}

"""A testset's compiled body, and the names of the shared setups that the testset uses."""
const Start = @NamedTuple{instance::Core.MethodInstance, setups::Vector{Symbol}}

"""
    method_place(tracker, method)

The current place of `method`. `tracker` is CodeTracking when it is loaded, and holds the places that Revise moved.
Revise lists every method of a file before it moves one of them, so a method that it does not list stands where Julia
loaded it. CodeTracking's `whereis` has Revise search the whole package for such a method, and warn about each closure.
"""
method_place(::Nothing, method::Method)::Place = (; file = String(method.file), line = Int(method.line))
function method_place(tracker::Module, method::Method)::Place
    key = Base.invokelatest(getglobal(tracker, :MethodInfoKey), method)
    listed = Base.invokelatest(get, getglobal(tracker, :method_info), key, missing)
    if ismissing(listed)
        return method_place(nothing, method)
    end
    place = first(last(listed))::LineNumberNode
    return (; file = String(place.file), line = place.line)
end

"""
The code whose reach a map records. `modules` are the package under test and its extensions,
and `homes` those with their inner modules.
The modules of the tests, and of the scripts that they include, count too (`in_code`).
`setups` are the modules of the shared test setups.

`loaded` holds, for each name, the statements at the top level of a file that assign or fill
it (`load_items`). They run as their module loads, which leaves no edge.

`world` is the world age at which the run started. Code that a later item made invalid still
ran, so its edges count.

`items` are the parsed items of the tracked files, and `files` the numbers of each file's items.
`scripts` holds the scripts that gave a module its methods.
`found` keeps where each method is written (`definition_number`).
"""
struct Code
    package::Module
    modules::Vector{Module}
    homes::Vector{Module}
    setups::Vector{Module}
    loaded::Dict{Symbol, Vector{Fallout.Item}}
    items::Vector{Fallout.Located}
    files::Dict{String, Vector{Int}}
    scripts::Dict{Module, Vector{String}}
    placements::StaticMap.Placements
    tracker::Union{Nothing, Module}
    found::IdDict{Method, Int}
    world::UInt
end

function Code(
        package::Module, setups::AbstractVector{Module}, items::AbstractVector{Fallout.Located},
        placements::StaticMap.Placements, world::UInt; scripts::AbstractDict{Module, Vector{String}} = Dict{Module, Vector{String}}(),
    )::Code
    files = Dict{String, Vector{Int}}()
    for (number, located) in enumerate(items)
        push!(get!(Vector{Int}, files, located.path), number)
    end
    modules = package_modules(package)
    return Code(package, modules, inner_modules(modules), setups, load_items(items), items, files, scripts, placements, get(Base.loaded_modules, CODE_TRACKING, nothing), IdDict{Method, Int}(), world)
end

"""
    load_items(items)

The statements that run as a module loads, by the names whose values they decide.
An assignment decides the names it defines. The code of a shared setup also decides the setup.
Any other statement (`HANDLERS[:a] = f`, `push!(HANDLERS, f)`) can fill each name it mentions.
A struct, a macro and an import run nothing that a call can miss.
"""
function load_items(items::AbstractVector{Fallout.Located})::Dict{Symbol, Vector{Fallout.Item}}
    loaded = Dict{Symbol, Vector{Fallout.Item}}()
    for item in Iterators.map(located -> located.item, items)
        names = if isempty(item.keys) && item.kind in (:binding, :other) && !declaration(item)
            item.mentions
        elseif item.kind == :binding && (isempty(item.name) || in_setup(item))
            item.keys
        else
            String[]
        end
        foreach(name -> push!(get!(Vector{Fallout.Item}, loaded, Symbol(name)), item), names)
    end
    return loaded
end

"""Whether `item` is code of a shared test setup or of a module in it: such an item has the name of the setup that it stands in."""
in_setup(item::Fallout.Item)::Bool = !isempty(item.name) && item.name in split(item.scope, '.')

"""The package and its loaded extensions. Julia derives an extension's id from the id of its package."""
function package_modules(package::Module)::Vector{Module}
    parent = Base.PkgId(package)
    extensions = [
        loaded for (id, loaded) in Base.loaded_modules
            if parent.uuid !== nothing && id.uuid == Base.uuid5(parent.uuid, id.name)
    ]
    return vcat(package, extensions)
end

"""The `modules` and their inner modules."""
function inner_modules(modules::AbstractVector{Module})::Vector{Module}
    homes = collect(Module, modules)
    for home in homes, name in names(home; all = true)
        if isdefined(home, name)
            inner = getglobal(home, name)
            if inner isa Module && inner !== home && parentmodule(inner) === home
                push!(homes, inner)
            end
        end
    end
    return homes
end

"""
    load_calls(code)

The callable types that a package runs as it loads, before every testset: its `__init__`
functions, and what its top-level statements call (`register_defaults!()`). An assignment
counts for the readers of its name (`load_mentions!`), so here only its calls with an effect
count (`effects!`). A macro of the package counts too, since its code can call anything.
"""
function load_calls(code::Code)::Base.IdSet{Any}
    found = Base.IdSet{Any}()
    statements = load_statements(Fallout.Item[located.item for located in code.items])
    for home in code.homes
        statement_calls!(found, code, home, statements)
        if isdefined(home, :__init__)
            mention_callable!(found, getglobal(home, :__init__))
        end
    end
    return found
end

"""A statement that runs as its module loads, and its syntax."""
const Statement = @NamedTuple{item::Fallout.Item, parsed::Expr}

"""The statements among `items` that run as their module loads."""
load_statements(items::AbstractVector{Fallout.Item})::Vector{Statement} =
    [(; item, parsed = Meta.parseall(item.text)) for item in items if item.kind in (:binding, :other) && !declaration(item)]

"""Add the callable types that those of `statements` that can stand in module `home` call, for their effects alone if they assign a name."""
function statement_calls!(found::Base.IdSet{Any}, code::Code, home::Module, statements::AbstractVector{Statement})::Nothing
    path = String.(collect(fullname(home)))
    for (; item, parsed) in Iterators.filter(statement -> stands_in(statement.item, path), statements)
        if item.kind == :binding
            effects!(found, code, home, parsed)
        else
            called!(found, code, home, parsed, false)
        end
        own_macros!(found, code, home, parsed)
    end
    return nothing
end

"""
    called!(found, code, home, part, in_call)

Add the callable types that `part` of a top-level statement of module `home` calls or hands to
a call. A definition calls nothing yet. `in_call` tells whether `part` stands in a call.
"""
function called!(found::Base.IdSet{Any}, code::Code, home::Module, part::Expr, in_call::Bool)::Nothing
    if defines(part) || calls_nothing(code, home, part)
        return nothing
    elseif part.head == :. && last(part.args) isa QuoteNode
        owner = resolved(home, first(part.args))
        return owner isa Module ? called!(found, code, owner, last(part.args).value, in_call) : nothing
    end
    inner = part.head == :macrocall ? part.args[3:end] : part.args
    return foreach(argument -> called!(found, code, home, argument, in_call || part.head in (:call, :.)), inner)
end
called!(found::Base.IdSet{Any}, code::Code, home::Module, part::Symbol, in_call::Bool)::Nothing =
    in_call ? mention!(found, code, GlobalRef(home, part)) : nothing
called!(::Base.IdSet{Any}, ::Code, ::Module, @nospecialize(::Any), ::Bool)::Nothing = nothing

"""
    effects!(found, code, home, part)

Add what `called!` adds for the calls in an assignment that can change other state: those whose
results nothing keeps (`(register(); 1)`), and those of a function named `f!`.
"""
function effects!(found::Base.IdSet{Any}, code::Code, home::Module, part::Expr)::Nothing
    if defines(part) || part.head == :->
        return nothing
    elseif part.head == :block
        foreach(argument -> called!(found, code, home, argument, false), part.args[1:(end - 1)])
    elseif part.head == :call && endswith(string(first(part.args)), '!')
        return called!(found, code, home, part, false)
    end
    return foreach(argument -> effects!(found, code, home, argument), part.args)
end
effects!(::Base.IdSet{Any}, ::Code, ::Module, @nospecialize(::Any))::Nothing = nothing

"""
    own_macros!(found, code, home, part)

Add the macros of the package that `part` invokes outside a definition. The code that a macro
quotes follows from it (`mention!`).
"""
function own_macros!(found::Base.IdSet{Any}, code::Code, home::Module, part::Expr)::Nothing
    if defines(part) || calls_nothing(code, home, part)
        return nothing
    elseif part.head == :macrocall
        invoked = resolved(home, first(part.args))
        if invoked isa Function && in_code(code, parentmodule(invoked))
            mention_callable!(found, invoked)
        end
    end
    return foreach(argument -> own_macros!(found, code, home, argument), part.args)
end
own_macros!(::Base.IdSet{Any}, ::Code, ::Module, @nospecialize(::Any))::Nothing = nothing

"""
The callable types that the shared setup `setup`, its inner modules and the scripts that they
include name or invoke as they load. They run before each testset that names the setup.
"""
function setup_calls(code::Code, setup::Module)::Base.IdSet{Any}
    found, name, homes = Base.IdSet{Any}(), nameof(setup), inner_modules([setup])
    scripts = unique(path for home in homes for path in get(Vector{String}, code.scripts, home))
    statements = load_statements(Fallout.Item[code.items[number].item for path in scripts for number in code.files[path]])
    for home in homes
        statement_calls!(found, code, home, statements)
        load_mentions!(found, code, Assignment[(; owner = home, name)])
        for item in get(Vector{Fallout.Item}, code.loaded, name)
            if in_setup(item) && item.name == String(name) && stands_in(item, String.(collect(fullname(home))))
                own_macros!(found, code, home, Meta.parseall(item.text))
            end
        end
    end
    return found
end

"""Macros of other packages whose code leaves nothing behind for a test: docstrings and precompile workloads."""
const LOAD_FREE_MACROS = (Symbol("@doc"), Symbol("@compile_workload"), Symbol("@setup_workload"))

"""Whether `condition` asks if its file is the program that Julia runs: `abspath(PROGRAM_FILE) == @__FILE__`. No file that is included is."""
function asks_program(condition::Expr)::Bool
    sides = condition.head == :call && first(condition.args) == :(==) ? condition.args[2:end] : Any[]
    return any(side -> Meta.isexpr(side, :macrocall) && first(side.args) == Symbol("@__FILE__"), sides) &&
        any(side -> side == :PROGRAM_FILE || Meta.isexpr(side, :call) && :PROGRAM_FILE in side.args, sides)
end
asks_program(@nospecialize(::Any))::Bool = false

"""Whether `part` runs none of the code that it names: `typeof(f)`, `precompile(f, types)`, one of `LOAD_FREE_MACROS`, or the main call of a script (`asks_program`)."""
function calls_nothing(code::Code, home::Module, part::Expr)::Bool
    if part.head == :call
        callee = resolved(home, first(part.args))
        return callee === typeof || callee === precompile
    elseif part.head == :macrocall
        invoked = resolved(home, first(part.args))
        return invoked isa Function && nameof(invoked) in LOAD_FREE_MACROS && !in_code(code, parentmodule(invoked))
    elseif part.head in (:&&, :if) && length(part.args) == 2
        return asks_program(first(part.args))
    end
    return false
end

"""What `name` (`f`, `Registry.f`) stands for in module `home`; `nothing` for a name without a value and for other code."""
resolved(home::Module, name::Symbol)::Any = isdefined(home, name) ? getglobal(home, name) : nothing
resolved(::Module, name::GlobalRef)::Any = resolved(name.mod, name.name)
function resolved(home::Module, name::Expr)::Any
    owner = name.head == :. && last(name.args) isa QuoteNode ? resolved(home, first(name.args)) : nothing
    return owner isa Module ? resolved(owner, last(name.args).value) : nothing
end
resolved(::Module, @nospecialize(::Any))::Nothing = nothing

"""Whether `part` defines a function, a macro or a type."""
defines(part::Expr)::Bool = part.head in (:function, :macro, :struct, :abstract, :primitive) || (part.head == :(=) && has_arguments(first(part.args)))

"""Whether the left side of an assignment is a function's signature (`f(x)::Int where {T}`)."""
has_arguments(left::Expr)::Bool = left.head == :call || (left.head in (:where, :(::)) && has_arguments(first(left.args)))
has_arguments(@nospecialize(::Any))::Bool = false

"""Whether `item` only declares names: `using`, `import`, `export` or `public`."""
declaration(item::Fallout.Item)::Bool = occursin(r"^\s*(using|import|export|public)\b", item.text)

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
    files = code.files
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

"""
    definition_number(code, method)

The number of the `Definition` that holds `method`, 0 outside the tracked files. A macro or a
struct can write a method that no function of its file holds. Such a method has the number of
the item at its line in `code.items`, negated.
"""
function definition_number(code::Code, method::Method)::Int
    return get!(code.found, method) do
        if !in_code(code, method.module)
            return 0
        end
        (; file, line) = method_place(code.tracker, method)
        path = tracked_file(code, file)
        if isempty(path)
            return 0
        end
        if haskey(code.placements.files, path)
            number = StaticMap.place_at(code.placements.files[path], line)
            if number > 0
                return number
            end
        end
        holder = findfirst(number -> Fallout.holds_line(code.items[number].item, line), code.files[path])
        return holder === nothing ? 0 : -code.files[path][holder]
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

"""The type `X` of a type `Type{X}`. Julia 1.14 deprecates the `parameters` of such a type."""
built_type(@nospecialize(type::Any))::Any = isdefined(Base, :type_parameter) ? Base.type_parameter(type) : first(type.parameters)

"""The type that calls of `type`'s constructors have. An abstract type stands for its own alone, not for its subtypes'."""
function constructor_type(@nospecialize(type::Type))::Type
    if isabstracttype(type)
        return Type{type}
    end
    return Type{<:type}
end

"""The names under which a method of callables of type `type` can stand: its own and those of the types above it."""
function callable_names(@nospecialize(type::Any))::Vector{Core.TypeName}
    inner = Base.unwrap_unionall(type)
    if Base.isType(inner)
        inner = Base.unwrap_unionall(built_type(inner))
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

"""A tracked method and the type of its callable."""
const IndexedMethod = @NamedTuple{callable::Any, method::Method}

"""
The tracked methods by the name of their callable's type. `general` holds those whose callable has
no single name (`(f::F)(x) where F`). One index costs one visit of Julia's method table; a search
of the table for each callable costs a visit each. `matches` keeps the answers of `methods_of`,
`nothing` for a type without a method.
"""
struct MethodIndex
    named::IdDict{Core.TypeName, Vector{IndexedMethod}}
    general::Vector{IndexedMethod}
    matches::IdDict{Any, Union{Nothing, Vector{Method}}}
end

function MethodIndex(code::Code)::MethodIndex
    index = MethodIndex(IdDict{Core.TypeName, Vector{IndexedMethod}}(), IndexedMethod[], IdDict{Any, Union{Nothing, Vector{Method}}}())
    Base.visit(Core.methodtable) do method::Method
        if definition_number(code, method) != 0
            callable = called_type(method.sig)
            names = callable_names(callable)
            place = isempty(names) ? index.general : get!(Vector{IndexedMethod}, index.named, first(names))
            push!(place, (; callable, method))
        end
        return nothing
    end
    return index
end

"""
The tracked methods of callables of type `type`, those that take their keywords included;
`nothing` when it has none.
A closure or a comprehension that captures `type` would compile again for each type.
"""
function methods_of(index::MethodIndex, @nospecialize(type::Any))::Union{Nothing, Vector{Method}}
    # `nothing` is an answer, so `missing` stands for a type that has none yet.
    known = get(index.matches, type, missing)
    if known !== missing
        return known
    end
    found = Method[]
    matching!(found, index.general, type)
    for name in callable_names(type)
        listed = get(index.named, name, nothing)
        if listed !== nothing
            matching!(found, listed, type)
        end
    end
    return index.matches[type] = isempty(found) ? nothing : found
end

"""Add the methods among `listed` whose callable can have type `type` to `found`."""
function matching!(found::AbstractVector{Method}, listed::AbstractVector{IndexedMethod}, @nospecialize(type::Any))::Nothing
    for (; callable, method) in listed
        if typeintersect(callable, type) !== Union{}
            push!(found, method)
        end
    end
    return nothing
end

"""
    is_callable(index, type)

Whether a value of type `type` can stand for a call: a function, or a value of a type that has
tracked methods of its own. Constructors have a type of their own (`constructor_type`).
"""
function is_callable(index::MethodIndex, @nospecialize(type::Any))::Bool
    if type === Function || type === Any || Base.isType(Base.unwrap_unionall(type))
        return false
    end
    return type <: Function || methods_of(index, type) !== nothing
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
    elseif Base.isType(body)
        inner_types!(seen, built_type(body))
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

The callable types that the source of `method` names. `Package.Inner.name` lowers to lookups in a
module (`looked_up`). Any other quoted name counts when the package defines it. A name assigned as a module loads stands for the
callables that its assignment names (`load_mentions!`).
"""
function mentions(method::Method, code::Code)::Base.IdSet{Any}
    found = Base.IdSet{Any}()
    if isdefined(method, :source) && method.source !== nothing
        globals = Dict{Int, Any}()
        for (position, part) in enumerate(Base.uncompressed_ir(method).code)
            mention!(found, code, part)
            name = looked_up(globals, part)
            if name !== nothing
                mention!(found, code, name)
                globals[position] = resolved(name.mod, name.name)
            end
        end
    end
    return found
end

"""
    looked_up(globals, part)

The global that a statement of lowered code reads: `name`, or `name` of a module (`Inner.name`,
`getfield(Inner, :name)`). `globals` holds what earlier statements read, by their positions.
"""
looked_up(::AbstractDict{<:Integer}, part::GlobalRef)::GlobalRef = part
function looked_up(globals::AbstractDict{<:Integer}, part::Expr)::Union{GlobalRef, Nothing}
    if part.head == :call && length(part.args) == 3
        lookup, home, name = part.args
        # `in` compares with `==`, which has no answer for an operand that holds `missing`.
        if any(Base.Fix1(===, operand(globals, lookup)), (getproperty, getfield, getglobal)) && name isa QuoteNode && name.value isa Symbol
            home = operand(globals, home)
            return home isa Module ? GlobalRef(home, name.value) : nothing
        end
    end
    return nothing
end
looked_up(::AbstractDict{<:Integer}, @nospecialize(::Any))::Nothing = nothing

"""The value of an operand that is a global, a literal module or an earlier statement in `globals`; `nothing` for any other."""
operand(globals::AbstractDict{<:Integer}, part::Core.SSAValue)::Any = get(globals, part.id, nothing)
operand(::AbstractDict{<:Integer}, @nospecialize(part::Any))::Any = part isa Module ? part : resolved(Main, part)

"""Add the callable types that `part` of a method's lowered code names to `found`."""
function mention!(found::Base.IdSet{Any}, code::Code, part::Expr)::Nothing
    return foreach(argument -> mention!(found, code, argument), part.args)
end
function mention!(found::Base.IdSet{Any}, code::Code, part::GlobalRef)::Nothing
    if isdefined(part.mod, part.name)
        named = getglobal(part.mod, part.name)
        mention_callable!(found, named)
        if in_code(code, part.mod)
            if !(named isa Union{Function, Type, Module})
                push!(found, typeof(named))
            end
            load_mentions!(found, code, part.mod, part.name)
        end
    end
    return nothing
end

"""
    load_identifiers(code, owner, name)

The identifiers in the code that decides the value of `name` of module `owner` as the module
loads. A function or a type is not filled, so only its own assignment counts.
"""
function load_identifiers(code::Code, owner::Module, name::Symbol)::Vector{Symbol}
    path = String[String(part) for part in fullname(owner)]
    fixed = isdefined(owner, name) && getglobal(owner, name) isa Union{Function, Type, Module}
    found = Set{String}()
    for item in get(Vector{Fallout.Item}, code.loaded, name)
        if stands_in(item, path) && !(fixed && !(String(name) in item.keys))
            union!(found, item.mentions)
        end
    end
    return Symbol.(collect(found))
end

"""
    stands_in(item, path)

Whether `item` can stand in the module of full name `path`. An item knows only the modules that
its file opens, so those must end the path. A test runner puts a shared setup in a module of
its own choice, so there only the modules from the setup on count.
"""
function stands_in(item::Fallout.Item, path::AbstractVector{<:AbstractString})::Bool
    opened = split(item.scope, '.'; keepempty = false)
    if in_setup(item)
        opened = opened[findfirst(==(item.name), opened):end]
    end
    return length(opened) <= length(path) && opened == path[(end - length(opened) + 1):end]
end

"""A name in the module that assigns it."""
const Assignment = @NamedTuple{owner::Module, name::Symbol}

"""
    imported(binding)

The binding that `binding` names after each import of one origin, and whether it is a constant
that modules in use export. Such a constant has no single origin.
"""
function imported(binding::Assignment)::@NamedTuple{binding::Assignment, exported::Bool}
    partition = lookup(binding)
    while Base.is_some_binding_imported(Base.binding_kind(partition))
        origin = (Base.partition_restriction(partition)::Core.Binding).globalref
        binding = (; owner = origin.mod, name = origin.name)
        partition = lookup(binding)
    end
    return (; binding, exported = Base.binding_kind(partition) == Base.PARTITION_KIND_IMPLICIT_CONST)
end

"""What `binding` names in the current world."""
lookup(binding::Assignment)::Core.BindingPartition =
    Base.lookup_binding_partition(Base.tls_world_age(), GlobalRef(binding.owner, binding.name))

"""
    assignments(home, name)

The assignments that give `name` of module `home` its value, through each import on the way.
Modules can export equal constants, and a module that uses several of them takes the value of
none in particular. Then every one of them counts, where `Base.binding_module` throws.
"""
function assignments(home::Module, name::Symbol)::Vector{Assignment}
    (; binding, exported) = imported((; owner = home, name))
    if !exported
        return [binding]
    end
    found, seen, queue = Assignment[], Set([binding]), [binding]
    while !isempty(queue)
        (; owner, name) = pop!(queue)
        for used in ccall(:jl_module_usings, Any, (Any,), owner)::Vector{Any}
            if Base.isexported(used, name)
                source = imported((; owner = used, name))
                if !(source.binding in seen)
                    push!(seen, source.binding)
                    push!(source.exported ? queue : found, source.binding)
                end
            end
        end
    end
    return found
end

"""
    load_mentions!(found, code, home, name)

Add the callable types named by the code that assigns `name` of module `home` as it loads.
Other names that such code assigns lead on to their own code.
The module that owns the assignment gives each name its meaning. So do the modules that the
assignment names (`Rules.make()`).
"""
load_mentions!(found::Base.IdSet{Any}, code::Code, home::Module, name::Symbol)::Nothing =
    load_mentions!(found, code, assignments(home, name))
function load_mentions!(found::Base.IdSet{Any}, code::Code, starts::AbstractVector{Assignment})::Nothing
    seen, queue = Set(starts), copy(starts)
    while !isempty(queue)
        binding = pop!(queue)
        identifiers = load_identifiers(code, binding.owner, binding.name)
        places = [binding.owner]
        for place in places, identifier in Iterators.filter(identifier -> isdefined(place, identifier), identifiers)
            named = getglobal(place, identifier)
            mention_callable!(found, named)
            if named isa Module
                if in_code(code, named) && !(named in places)
                    push!(places, named)
                end
            else
                for next in assignments(place, identifier)
                    if haskey(code.loaded, next.name) && !(next in seen)
                        push!(seen, next)
                        push!(queue, next)
                    end
                end
            end
        end
    end
    return nothing
end
function mention!(found::Base.IdSet{Any}, code::Code, part::QuoteNode)::Nothing
    if part.value isa Symbol
        return mention!(found, code, GlobalRef(code.package, part.value))
    elseif part.value isa Expr
        return foreach(home -> called!(found, code, home, part.value, false), code.homes)
    end
    return mention_callable!(found, part.value)
end
function mention!(found::Base.IdSet{Any}, code::Code, part::Core.ReturnNode)::Nothing
    return isdefined(part, :val) ? mention!(found, code, part.val) : nothing
end
mention!(found::Base.IdSet{Any}, code::Code, part::Core.GotoIfNot)::Nothing = mention!(found, code, part.cond)
mention!(::Base.IdSet{Any}, ::Code, @nospecialize(::Any))::Nothing = nothing

"""
    mention_callable!(found, callable)

Add the types of the calls that `callable` stands for. A function has one. A type has its
constructors, and the calls of its values: a value can wait in a table for a call without an edge.
"""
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
        push!(found, built, constructor_type(built))
    end
    return nothing
end
mention_callable!(::Base.IdSet{Any}, @nospecialize(::Any))::Nothing = nothing

# ---------------------------------------------------------------------------------------
# The graph of compiled code
# ---------------------------------------------------------------------------------------

"""
One node of the graph: a compiled method instance, or a callable type (`callable`).

`edges` are the instances that Julia recorded calls to. A callable type's are the compiled
tracked methods of it, or the method itself where nothing compiled it for that type.

`links` are the callable types that an instance's signature holds or its source names. A spawned
task and a stored function leave no edge to their call. Neither does a call that Julia looks up
as it runs, even beside a call of the same function that has an edge.

`needs` holds the names of the function types in an instance's signature. `makes` holds those
that its source names or creates. A run can make a call through a callable type only once it has
each function that the call `needs`.
"""
mutable struct Node
    callable::Bool
    definition::Int
    edges::Vector{Int}
    links::Vector{Int}
    needs::Vector{Core.TypeName}
    makes::Vector{Core.TypeName}
end

"""The number of the node that leads to what ran before every testset (`load_calls`)."""
const LOAD_NODE = 1

"""
The compiled code that some method instances reach, with the number of each node. The node
`LOAD_NODE` is no code of its own.
"""
struct CodeGraph
    numbers::IdDict{Any, Int}
    nodes::Vector{Node}
end

"""The number of `target`'s node; a new one waits in `queue` for its edges."""
function node_number!(graph::CodeGraph, queue::AbstractVector, @nospecialize(target::Any))::Int
    return get!(graph.numbers, target) do
        push!(queue, target)
        push!(graph.nodes, Node(!(target isa Union{Core.MethodInstance, Method}), 0, Int[], Int[], Core.TypeName[], Core.TypeName[]))
        return length(graph.nodes)
    end
end

"""
    CodeGraph(starts, code)

The graph of what the instances of `starts` reach, and of what ran before them.
"""
function CodeGraph(starts::AbstractVector{Start}, code::Code)::CodeGraph
    before = Node(false, 0, Int[], Int[], Core.TypeName[], Core.TypeName[])
    graph, queue, index = CodeGraph(IdDict{Any, Int}(), [before]), Any[], MethodIndex(code)
    link!(graph, queue, graph.nodes[LOAD_NODE], load_calls(code), index)
    foreach(start -> node_number!(graph, queue, start.instance), starts)
    loaded = [(; name = nameof(setup), found = setup_calls(code, setup)) for setup in code.setups]
    for start in starts, (; name, found) in loaded
        if name in start.setups
            link!(graph, queue, graph.nodes[graph.numbers[start.instance]], found, index)
        end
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
        # An interrupt reaches a task only where it yields, and this walk can take minutes.
        yield()
    end
    return nothing
end

"""Link `node` to the callable types among those that its source names, `found`."""
function link!(graph::CodeGraph, queue::AbstractVector, node::Node, found::Base.IdSet{Any}, index::MethodIndex)::Nothing
    for type in found
        described = Base.unwrap_unionall(type)
        if described <: Function
            push!(node.makes, described.name)
        end
        if Base.isType(described) || is_callable(index, type)
            push!(node.links, node_number!(graph, queue, type))
        end
    end
    return nothing
end

"""
Give a callable type's node its edges: the compiled instances of the tracked methods that it
can call. A method without one for this type can still run on another machine, so the method
itself stands for it.
"""
function connect!(graph::CodeGraph, queue::AbstractVector, node::Node, @nospecialize(type::Any), ::Code, index::MethodIndex)::Nothing
    for method in something(methods_of(index, type), ())
        compiled = false
        for instance in Base.specializations(method)
            if typeintersect(called_type(instance.specTypes), type) !== Union{}
                compiled = true
                push!(node.edges, node_number!(graph, queue, instance))
            end
        end
        if !compiled
            push!(node.edges, node_number!(graph, queue, method))
        end
    end
    return nothing
end

"""Give the node of a method that nothing compiled its definition and the links that its source names."""
function connect!(graph::CodeGraph, queue::AbstractVector, node::Node, method::Method, code::Code, index::MethodIndex)::Nothing
    node.definition = definition_number(code, method)
    return link!(graph, queue, node, mentions(method, code), index)
end

"""Give an instance's node its definition, edges and links."""
function connect!(graph::CodeGraph, queue::AbstractVector, node::Node, instance::Core.MethodInstance, code::Code, index::MethodIndex)::Nothing
    # Calls lead to methods alone: only a top-level thunk has a module here, and nothing calls one.
    method = instance.def::Method
    node.definition = definition_number(code, method)
    types = Base.IdSet{Any}()
    inner_types!(types, instance.specTypes)
    for type in types
        if is_callable(index, type)
            push!(node.links, node_number!(graph, queue, type))
            if type <: Function
                push!(node.needs, type.name)
            end
        end
    end
    foreach(target -> push!(node.edges, node_number!(graph, queue, target)), Fallout.compiled_callees(instance, code.world))
    if in_code(code, method.module)
        link!(graph, queue, node, mentions(method, code), index)
    end
    return nothing
end

"""
    reached(graph, start)

The numbers of the tracked methods that `start` and the package's load reach through edges and links
(`definition_number`). A callable type leads to an instance only once the code reached so far
names every function it `needs`.
"""
function reached(graph::CodeGraph, start::Core.MethodInstance)::Set{Int}
    queue = [LOAD_NODE, graph.numbers[start]]
    seen = falses(length(graph.nodes))
    seen[queue] .= true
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
        if node.definition != 0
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
    script_files(snapshot)

The Julia files of the snapshot that a module in `Main` got a method from, and those modules: test
files, and the helpers and scripts that they include. No macro of a test item marks such a helper.
"""
function script_files(snapshot::Fallout.Snapshot)::Dict{String, Set{Module}}
    root, tracker = realpath(snapshot.root), get(Base.loaded_modules, CODE_TRACKING, nothing)
    loaded = Dict{String, Set{Module}}()
    Base.visit(Core.methodtable) do method::Method
        if Base.moduleroot(method.module) === Main
            (; file) = method_place(tracker, method)
            if isfile(file)
                push!(get!(Set{Module}, loaded, Fallout.slashed(relpath(realpath(file), root))), method.module)
            end
        end
        return nothing
    end
    return filter!(in(Fallout.snapshot_source_files(snapshot, ["."])) ∘ first, loaded)
end

"""
    build(root, map_path, bodies; package, setups, milliseconds, world, tests, sources, runner, project, commit)

Write the map of a suite that this process has run. `bodies` holds, for each testset by name, the
function without arguments that ran it, and `milliseconds` how long it took. Leave out a testset
that failed or did not run: its reach is unknown, so the map gives it the status `no-coverage`,
and `select` picks it after every Julia edit.

`package` is the loaded package under test, and `setups` are the modules of the shared test
setups. `world` is `Base.get_world_counter()` as the run started: a later item can replace a
method that an earlier one called. The other keywords are those of `fallout build`. A relative `map_path` starts at `root`.
The map also covers the scripts and test helpers that the run loaded (`script_files`).
The tree must match `commit`, and the process must have loaded this tree's code.

A testset's `names` are those that select it when a change touches them: the names of the
statements (a macro call, a struct) that wrote a method it reaches.
"""
function build(
        root::AbstractString, map_path::AbstractString, bodies::AbstractDict{<:AbstractString, <:Function};
        package::Module, setups::AbstractVector{Module}, milliseconds::AbstractDict{<:AbstractString, <:Integer}, world::UInt, tests::AbstractString,
        sources::AbstractVector{<:AbstractString}, runner::AbstractString, project::AbstractString,
        commit::AbstractString,
    )::Nothing
    return Base.invokelatest(
        build_latest, root, map_path, bodies;
        package, setups, milliseconds, world, tests, sources, runner, project, commit,
    )
end

"""
    build_latest(root, map_path, bodies; options...)

`build` in the newest world. The caller's world can be older than the suite's modules, and `names`
then lists nothing of theirs.
"""
function build_latest(
        root::AbstractString, map_path::AbstractString, bodies::AbstractDict{<:AbstractString, <:Function};
        package::Module, setups::AbstractVector{Module}, milliseconds::AbstractDict{<:AbstractString, <:Integer}, world::UInt, tests::AbstractString,
        sources::AbstractVector{<:AbstractString}, runner::AbstractString, project::AbstractString,
        commit::AbstractString,
    )::Nothing
    # Git names a file `src/a.jl`, never `./src/a.jl`.
    tests, runner, project = Fallout.path_option.((tests, runner, project))
    sources = Fallout.path_option.(sources)
    layout = Fallout.Layout(root; tests, suites = "", suite_pattern = Fallout.DEFAULT_SUITE_PATTERN)
    # A branch or `HEAD` moves; the map must keep naming this tree.
    revision = String(strip(Fallout.git(root, "rev-parse", "--verify", string(commit, "^{commit}"))))
    snapshot = Fallout.Snapshot(String(root), "")
    located = Fallout.test_items(snapshot, layout)
    test_files = unique(entry.path for entry in located)
    names = [entry.item.name for entry in located if entry.item.kind == :testset]
    unknown = setdiff(keys(bodies), names)
    if !isempty(unknown)
        error("no testset in ", tests, " is called ", join(sort!(collect(unknown)), ", "))
    end
    source_files = Fallout.snapshot_source_files(snapshot, sources)
    loaded = script_files(snapshot)
    scripts = sort!(collect(setdiff(keys(loaded), source_files, test_files)))
    Fallout.require_committed(root, revision, layout, runner, sources, project; scripts)
    append!(source_files, scripts)
    files = union(source_files, test_files)
    parsed = Dict(path => Fallout.items_at(snapshot, path, true) for path in files)
    definitions = collect(
        StaticMap.Definition,
        Iterators.flatten((StaticMap.function_definitions(parsed[path], path, path in source_files) for path in files)),
    )
    setup_names = Set(String.(nameof.(setups)))
    used = Dict(entry.item.name => Symbol.(collect(intersect(entry.item.mentions, setup_names))) for entry in located if entry.item.kind == :testset)
    counts = Dict{String, Int}()
    foreach(name -> counts[name] = get(counts, name, 0) + 1, names)
    starts = Dict{String, Start}()
    # `bodies` holds one body of a repeated name, so no testset of that name has a known reach.
    for (name, body) in Iterators.filter(entry -> counts[first(entry)] == 1, bodies)
        instance = Base.method_instance(body, ())
        if instance === nothing || !isdefined(instance, :cache)
            error("testset ", name, " has not run in this process")
        end
        starts[name] = (; instance, setups = used[name])
    end
    items = vcat(located, [Fallout.Located(path, item) for path in source_files for item in parsed[path]])
    loaded_by = Dict{Module, Vector{String}}()
    for path in scripts, home in loaded[path]
        push!(get!(Vector{String}, loaded_by, home), path)
    end
    code = Code(package, setups, items, StaticMap.placements_of(root, definitions), world; scripts = loaded_by)
    graph = CodeGraph(collect(Start, values(starts)), code)
    walks = Dict(name => Threads.@spawn(reached(graph, start.instance)) for (name, start) in starts)
    offsets = StaticMap.source_offsets(definitions)
    is_source = Set(source_files)
    written = Dict(
        name => Set{String}(
            key for number in fetch(walk) if number < 0 && code.items[-number].path in is_source
                for key in Fallout.binding_keys(code.items[-number].item)
        ) for (name, walk) in walks
    )
    every_name = sort!(collect(reduce(union!, values(written); init = Set{String}())))
    name_numbers = Dict(name => number for (number, name) in enumerate(every_name))
    testsets = Dict{String, Any}(
        name => Dict{String, Any}(
            "status" => haskey(walks, name) ? "ok" : "no-coverage",
            "ms" => get(milliseconds, name, 0),
            "functions" => haskey(walks, name) ? StaticMap.function_positions(definitions, offsets, filter(>(0), fetch(walks[name]))) : Dict{String, Any}(),
            "names" => Fallout.ranges_text(Int[name_numbers[key] for key in get(Set{String}, written, name)]),
        )
            for name in names
    )
    meta = Dict{String, Any}(
        Fallout.layout_meta(layout)...,
        "commit" => revision, "built" => string(Dates.now()), "julia" => string(VERSION), "compiled" => true,
        "runner" => runner, "project" => project, "sources" => sources, "scripts" => scripts,
        "environment" => Fallout.environment_digest(root, sources, project),
    )
    document = Dict{String, Any}(
        "meta" => meta, "names" => every_name, "definitions" => StaticMap.definition_headers(definitions, source_files), "testsets" => testsets,
    )
    path = joinpath(root, map_path)
    mkpath(dirname(path))
    open(io -> TOML.print(io, document; sorted = true), path, "w")
    return nothing
end

end # module CompiledMap
